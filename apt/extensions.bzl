"apt extensions"

load("@bazel_tools//tools/build_defs/repo:utils.bzl", "read_netrc", "read_user_netrc", "use_netrc")
load("@package_metadata//purl:purl.bzl", "purl")
load("//apt/private:apt_deb_repository.bzl", "deb_repository")
load("//apt/private:apt_dep_resolver.bzl", "dependency_resolver")
load("//apt/private:deb_filemap.bzl", "deb_filemap")
load("//apt/private:deb_import.bzl", "deb_import")
load("//apt/private:lockfile.bzl", "lockfile")
load("//apt/private:pgp.bzl", "pgp")
load("//apt/private:translate_dependency_set.bzl", "check_template_variable_collision", "translate_dependency_set")
load("//apt/private:util.bzl", "util")
load("//apt/private:version_constraint.bzl", "version_constraint")

# https://wiki.debian.org/SupportedArchitectures
ALL_SUPPORTED_ARCHES = ["armel", "armhf", "arm64", "i386", "amd64", "mips64el", "ppc64el", "x390x"]

ITERATION_MAX = 2147483646

# PURL namespaces (vendors) accepted for derived vendors under `apt.settings(strict_vendor = True)`.
KNOWN_VENDORS = ["debian", "ubuntu"]

# Normalized Release `Origin` values (see `normalize_vendor`) of official
# sub-archives whose packages belong to a distribution with a different `Origin`.
ORIGIN_ALIASES = {
    "debian-backports": "debian",
}

def _get_auth(mctx, urls):
    """Given the list of URLs obtain the correct auth dict."""
    if "NETRC" in mctx.os.environ:
        netrc = read_netrc(mctx, mctx.os.environ["NETRC"])
    else:
        netrc = read_user_netrc(mctx)
    return use_netrc(netrc, urls, {})

def _start_downloads(mctx, urls, dist, comp, arch, integrity, source_id, cached_format = None, hashes = None):
    """Initiate package index downloads with block=False.

    If cached_format is set, only that extension is attempted — avoiding
    404 warnings for formats the remote doesn't serve.
    """
    target_triple = "{}/{}/{}".format(dist, comp, arch)

    # See https://linux.die.net/man/1/xz , https://linux.die.net/man/1/gzip , and https://linux.die.net/man/1/bzip2
    #  --keep       -> keep the original file (Bazel might be still committing the output to the cache)
    #  --force      -> overwrite the output if it exists
    #  --decompress -> decompress
    # Order of these matter, we want to try the one that is most likely first.
    extensions = [
        (".xz", ["xz", "--decompress", "--keep", "--force"]),
        (".gz", ["gzip", "--decompress", "--keep", "--force"]),
        (".bz2", ["bzip2", "--decompress", "--keep", "--force"]),
        ("", ["true"]),
    ]

    # Filter extensions if we have verified hashes from Release file
    if hashes != None:
        available_extensions = []
        for (ext, cmd) in extensions:
            path = "{}/binary-{}/Packages{}".format(comp, arch, ext)
            if path in hashes:
                available_extensions.append((ext, cmd))
        extensions = available_extensions
        if not extensions:
            fail("No Packages index found in Release file for suite '{}', component '{}', arch '{}'".format(dist, comp, arch))

    if cached_format != None:
        extensions = [(ext, cmd) for (ext, cmd) in extensions if ext == cached_format]

    base_auth = _get_auth(mctx, urls)
    tokens = []

    for (url_idx, url) in enumerate(urls):
        for (ext, cmd) in extensions:
            # Each (url, ext) gets a unique output directory to prevent
            # concurrent downloads from clobbering each other's files.
            # Without this, the uncompressed variant ("") and a decompressed
            # .xz/.gz/.bz2 would both write to the same final path.
            ext_name = ext.lstrip(".") if ext else "raw"
            output = "{}/{}/{}/{}/Packages{}".format(source_id, target_triple, url_idx, ext_name, ext)
            path = "{}/binary-{}/Packages{}".format(comp, arch, ext)
            dist_url = "{}/dists/{}/{}".format(url, dist, path)

            auth = {}
            if url in base_auth:
                auth = {dist_url: base_auth[url]}

            sha256 = ""
            if hashes != None:
                if path not in hashes:
                    fail("Missing SHA256 checksum in Release file for '{}' (suite '{}', component '{}', arch '{}')".format(
                        path,
                        dist,
                        comp,
                        arch,
                    ))
                sha256 = hashes[path]

            token = mctx.download(
                url = dist_url,
                output = output,
                integrity = integrity if hashes == None else "",
                sha256 = sha256,
                allow_fail = True,
                auth = auth,
                block = False,
            )
            tokens.append((ext, cmd, url, output, token))
    return tokens

def _resolve_downloads(mctx, tokens):
    """Wait on tokens in priority order, decompress the first success.

    Returns (output_path, url, integrity, ext) on success.
    """
    failed_attempts = []
    result = None
    for (ext, cmd, url, output, token) in tokens:
        download = token.wait()
        decompress_r = None
        if result != None:
            continue
        if download.success:
            decompress_r = mctx.execute(cmd + [output])
            if decompress_r.return_code == 0:
                result = (output.removesuffix(ext) if ext else output, url, download.integrity, ext)
                continue
        failed_attempts.append((url + "/.../Packages" + ext, download, decompress_r))
    if result != None:
        return result

    attempt_messages = []
    for (failed_url, download, decompress) in failed_attempts:
        reason = "unknown"
        if not download.success:
            reason = "Download failed. See warning above for details."
        elif decompress.return_code != 0:
            reason = "Decompression failed with non-zero exit code.\n\n{}\n{}".format(decompress.stderr, decompress.stdout)
        attempt_messages.append("""\n*) Failed '{}'\n\n{}""".format(failed_url, reason))

    fail("""
** Tried to download {} different package indices and all failed.

{}
        """.format(len(failed_attempts), "\n".join(attempt_messages)))

def _fetch_and_parse_sources(mctx, repo, glock, snapshot_indices, formats):
    """Fetch all package indices in parallel, then parse them.

    Returns a tuple `(used_keys, releases)`: the set (as a dict) of fact keys
    that belong to the current sources, so the caller can prune stale facts
    left behind by previous URLs, and per suite the `origin` and `codename`
    of its Release file (empty strings when the repository does not serve them).
    """
    pending = []
    seen = {}
    used_keys = {}
    releases = {}
    verified_releases = {}
    unverified_releases = {}

    def get_verified_release(dist, urls, gpg_keys):
        """Returns `(hashes, fields)` parsed from the GPG-verified Release file."""
        cache_key = (dist, tuple(urls), tuple([str(k) for k in gpg_keys]))
        if cache_key in verified_releases:
            return verified_releases[cache_key]
        release_content = pgp.download_and_verify_release(mctx, urls, dist, gpg_keys)
        release = (util.parse_release_file(release_content), util.parse_release_fields(release_content))
        verified_releases[cache_key] = release
        return release

    def get_unverified_release_fields(dist, urls):
        """Returns the header fields of the unverified Release file, or `{}` if none is served."""
        cache_key = (dist, tuple(urls))
        if cache_key in unverified_releases:
            return unverified_releases[cache_key]
        release_content = pgp.download_release_unverified(mctx, urls, dist)
        fields = util.parse_release_fields(release_content) if release_content != None else {}
        unverified_releases[cache_key] = fields
        return fields

    def record_release(dist, fields):
        release = releases.setdefault(dist, {"origin": "", "codename": ""})
        origin = fields.get("Origin", "")
        if origin and release["origin"] and origin != release["origin"]:
            # Only an error when the vendor has to be derived from the Origin.
            release["origin_conflict"] = (release["origin"], origin)
        if origin:
            release["origin"] = origin
        if not release["codename"]:
            release["codename"] = fields.get("Codename", "")

    for source_key, source in repo.sources().items():
        (urls, dist, component, architecture, gpg_keys) = source

        # Deduplicate: multiple dict entries can map to the same logical source
        # (one entry per URL in the urls list). Only process each unique
        # (URLs, dist, component, architecture) combination once.
        dedup_key = util.index_fact_key(dist, component, architecture, "Packages", urls)
        if dedup_key in seen:
            continue
        seen[dedup_key] = True

        # We assume that `url` does not contain a trailing forward slash when passing to
        # functions below. If one is present, remove it. Some HTTP servers do not handle
        # redirects properly when a path contains "//"
        urls = [url.rstrip("/") for url in urls]

        pkg_fact_key = util.index_fact_key(dist, component, architecture, "Packages", urls)
        used_keys[pkg_fact_key] = True
        if urls and all([util.is_snapshot_uri(url) for url in urls]):
            snapshot_indices[pkg_fact_key] = True

        # Check cached format info to avoid 404 warnings on subsequent runs
        cached_pkg_format = formats.get(pkg_fact_key)

        hashes = None
        if gpg_keys:
            (hashes, fields) = get_verified_release(dist, urls, gpg_keys)
        else:
            fields = get_unverified_release_fields(dist, urls)
        record_release(dist, fields)

        # Pass 1: Initiate all downloads with block=False
        # For snapshot suites, integrity hashes from facts enable instant cache hits.
        # Cached formats narrow downloads to only the known-good extension.
        mctx.report_progress("starting downloads: {}/{} for {}".format(dist, component, architecture))
        pkg_tokens = _start_downloads(
            mctx,
            urls,
            dist,
            component,
            architecture,
            glock.facts().get(pkg_fact_key, ""),
            source_id = len(seen),
            cached_format = cached_pkg_format,
            hashes = hashes,
        )

        pending.append((urls, dist, component, architecture, pkg_tokens, pkg_fact_key))

    # Pass 2: Wait, decompress, parse
    for (urls, dist, comp, arch, pkg_tokens, pkg_fk) in pending:
        if not pkg_tokens:
            continue
        mctx.report_progress("resolving Package indices: {}/{} for {}".format(dist, comp, arch))
        (output, url, integrity, ext) = _resolve_downloads(mctx, pkg_tokens)
        if pkg_fk in snapshot_indices:
            glock.facts()[pkg_fk] = integrity
        formats[pkg_fk] = ext

        mctx.report_progress("parsing Package indices: {}/{} for {}".format(dist, comp, arch))
        repo.parse_package_index(mctx.read(output), urls, dist)

    return (used_keys, releases)

def compute_package_repo_modes(packages, roots_by_mode):
    modes = {}

    for (mergedusr, roots) in roots_by_mode.items():
        pending = roots.keys()
        seen = {}

        for _ in range(len(packages)):
            if not pending:
                break

            current = pending
            pending = []
            for package_key in current:
                if package_key in seen:
                    continue
                if package_key not in packages:
                    fail("illegal state: package %s is not in lockfile" % package_key)

                seen[package_key] = True
                modes.setdefault(package_key, {})[mergedusr] = True
                pending.extend(packages[package_key]["depends_on"])

        if pending:
            fail("dependency traversal for package repository generation did not converge")

    return modes

def filter_package_templates(package_templates, depset_name):
    """Filters package templates applicable to a specific dependency set.

    Args:
        package_templates: list of package template dictionaries.
        depset_name: name of the dependency set.

    Returns:
        A list of package template dictionaries applicable to depset_name.
    """
    return [
        pt
        for pt in package_templates
        if not pt.get("dependency_sets") or depset_name in pt["dependency_sets"]
    ]

def normalize_vendor(origin):
    """Normalizes a Release `Origin` into a PURL namespace (vendor).

    The value is lowercased, runs of whitespace become a single `-`, and the
    origins of official sub-archives listed in `ORIGIN_ALIASES` are mapped to
    their distribution (e.g. `Debian Backports` -> `debian`).

    Args:
        origin: the `Origin` field of a Release file.

    Returns:
        The normalized vendor, or an empty string if `origin` is blank.
    """
    words = [w for w in origin.lower().replace("\t", " ").split(" ") if w]
    derived = "-".join(words)
    return ORIGIN_ALIASES.get(derived, derived)

def package_purl(vendor, name, version, arch, distro = "", sha256 = "", file_name = ""):
    """Builds the PURL of a Debian package, e.g. `pkg:deb/debian/curl@7.50.3-1?arch=i386&distro=jessie`.

    Args:
        vendor: the PURL namespace, see `resolve_vendor`.
        name: the binary package name.
        version: the package version.
        arch: the package architecture.
        distro: the distribution codename, added as the `distro` qualifier when non-empty.
        sha256: the hex SHA-256 of the `.deb`, added as the `checksum` qualifier (`sha256:<hex>`) when non-empty.
        file_name: the file name of the `.deb`, added as the `file_name` qualifier when non-empty.

    Returns:
        The PURL string.
    """
    builder = purl.builder() \
        .type("deb") \
        .namespace(vendor) \
        .name(name) \
        .version(version) \
        .add_qualifier("arch", arch)
    if sha256:
        builder = builder.add_qualifier("checksum", "sha256:" + sha256)
    if file_name:
        builder = builder.add_qualifier("file_name", file_name)
    if distro:
        builder = builder.add_qualifier("distro", distro)
    return builder.build()

def resolve_vendor(suite, vendor, origin, strict):
    """Resolves the PURL namespace (vendor) for the packages of a suite.

    An explicit `vendor` on `apt.sources_list` always wins (lowercased, as the
    PURL spec requires). Otherwise the vendor is derived from the `Origin` field
    of the suite's Release file, see `normalize_vendor`. With
    `apt.settings(strict_vendor = True)`, a derived vendor must be one of
    `KNOWN_VENDORS`; any other `Origin` requires an explicit `vendor`.

    Args:
        suite: name of the suite, used in error messages.
        vendor: the explicit `vendor` from `apt.sources_list`, or empty.
        origin: the `Origin` field of the suite's Release file, or empty.
        strict: whether `apt.settings(strict_vendor = True)` is set.

    Returns:
        The vendor to use as the PURL namespace.
    """
    if vendor:
        return vendor.lower()

    derived = normalize_vendor(origin)
    if not derived:
        fail(
            "Could not determine the PURL vendor for suite `{}`: its Release/InRelease file has no `Origin` field (or could not be downloaded). ".format(suite) +
            "Set `vendor` explicitly on the matching `apt.sources_list`.",
        )

    if strict and derived not in KNOWN_VENDORS:
        fail(
            "The Release `Origin` of suite `{}` is `{}`, which is not one of {} and `apt.settings(strict_vendor = True)` is set. ".format(suite, origin, KNOWN_VENDORS) +
            "Set `vendor` explicitly on the matching `apt.sources_list`.",
        )

    return derived

def _distroless_extension(mctx):
    # Detect facts API availability
    use_facts = hasattr(mctx, "facts")
    cached_facts = mctx.facts if use_facts else {}

    # Seed glock from facts or lockfile
    if use_facts:
        glock = lockfile.empty(mctx)
        for (k, v) in cached_facts.get("indices", {}).items():
            glock.facts()[k] = v
    else:
        # as-in-mach 9
        glock = lockfile.merge(mctx, [
            lockfile.from_json(mctx, mctx.read(lock.into))
            for mod in mctx.modules
            for lock in mod.tags.lock
        ])

    snapshot_indices = {}

    repo = deb_repository.new()
    resolver = dependency_resolver.new(repo)

    strict_vendor = False
    for mod in mctx.modules:
        if not mod.tags.settings:
            continue
        if not mod.is_root:
            fail("apt.settings can only be declared by the root module, but was declared in module '{}'.".format(mod.name))
        if len(mod.tags.settings) > 1:
            fail("There can only be one apt.settings per module.")
        strict_vendor = mod.tags.settings[0].strict_vendor

    for mod in mctx.modules:
        # TODO: also enfore that every module explicitly lists their sources_list
        # otherwise they'll break if the sources_list that the module depends on
        # magically disappears.
        for sl in mod.tags.sources_list:
            uris = [uri.removeprefix("mirror+") for uri in sl.uris]
            architectures = sl.architectures
            gpg_keys = list(sl.gpg_keys)

            if gpg_keys and sl.allow_unsigned:
                fail(
                    "\n\nRepository source for suite(s) {} from {} specified both GPG keyring(s) and `allow_unsigned = True`.\n\n".format(sl.suites, sl.uris) +
                    "These options are mutually exclusive. Either remove `allow_unsigned = True` to enable signature verification, or remove `gpg_keys` to allow unsigned repositories.\n",
                )

            if not gpg_keys and not sl.allow_unsigned:
                fail(
                    "\n\nRepository source for suite(s) {} from {} has no GPG/OpenPGP keyring specified (`gpg_keys`).\n\n".format(sl.suites, sl.uris) +
                    "Cryptographic OpenPGP signature verification is required by default to guarantee repository integrity.\n" +
                    "To resolve this, either:\n" +
                    "  1 - Provide the repository GPG keyring(s) via `gpg_keys = [\"//keys:debian.gpg\"]` (or `.asc`).\n" +
                    "  2 - Explicitly allow unsigned repositories by setting `allow_unsigned = True` in `apt.sources_list`.\n",
                )

            for suite in sl.suites:
                glock.add_source(
                    suite,
                    uris = uris,
                    types = sl.types,
                    components = sl.components,
                    architectures = architectures,
                    vendor = sl.vendor,
                )

                repo.add_source(
                    (uris, suite, sl.components, architectures, tuple(gpg_keys)),
                )

    # Seed cached formats from facts (which extensions each remote serves)
    formats = dict(cached_facts.get("formats", {}))

    # Fetch all sources_list in parallel and parse them. `used_keys` is the set
    # of fact keys for the current sources, used below to prune stale facts.
    (used_keys, releases) = _fetch_and_parse_sources(mctx, repo, glock, snapshot_indices, formats)

    sources = glock.sources()

    # Resolve the PURL namespace (vendor) of each suite from its explicit
    # `vendor` or from the `Origin` of its Release file, and the PURL `distro`
    # qualifier from the Release `Codename` (falling back to the suite name).
    for suite in sources.keys():
        release = releases.get(suite, {})
        if release.get("origin_conflict") and not sources[suite].get("vendor", ""):
            fail("suite `%s` is served with conflicting Release `Origin` values: `%s` and `%s`. Set `vendor` explicitly on the matching `apt.sources_list`." % ((suite,) + release["origin_conflict"]))
        sources[suite]["vendor"] = resolve_vendor(suite, sources[suite].get("vendor", ""), release.get("origin", ""), strict_vendor)
        # The release codename without the archive pocket (`trixie-security` -> `trixie`), the way
        # OSV spells it: the Release file of a pocket names the pocket as its `Codename`.
        distro = release.get("codename", "") or suite
        for pocket in ["-security", "-updates", "-backports", "-proposed"]:
            distro = distro.removesuffix(pocket)
        sources[suite]["distro"] = distro
    dependency_sets = glock.dependency_sets()

    resolution_queue = []
    already_resolved = {}
    dependency_set_mergedusr = {}
    package_repo_roots = {
        False: {},
        True: {},
    }

    for mod in mctx.modules:
        for install in mod.tags.install:
            if install.dependency_set:
                current_mergedusr = dependency_set_mergedusr.get(install.dependency_set, False)
                dependency_set_mergedusr[install.dependency_set] = current_mergedusr or install.mergedusr

            for dep_constraint in install.packages:
                constraint = version_constraint.parse_dep(dep_constraint)
                architectures = constraint["arch"]
                if not architectures:
                    # For cases where architecture for the package is not specified we need
                    # to first find out which source contains the package. in order to do
                    # that we first need to resolve the package for amd64 architecture.
                    # Once the repository is found, then resolve the package for all the
                    # architectures the repository supports.
                    (package, warning) = resolver.resolve_package(
                        name = constraint["name"],
                        version = constraint["version"],
                        arch = "amd64",
                        suites = install.suites,
                    )
                    if warning:
                        util.warning(mctx, warning)

                    # If the package is not found then add the package
                    # to the resolution_queue to let the resolver handle
                    # the error messages.
                    if not package:
                        resolution_queue.append((
                            install.dependency_set,
                            constraint["name"],
                            constraint["version"],
                            "amd64",
                            install.suites,
                            install.mergedusr,
                            False,
                        ))
                        continue

                    source = sources[package["Dist"]]
                    architectures = source["architectures"]

                for arch in architectures:
                    resolution_queue.append((
                        install.dependency_set,
                        constraint["name"],
                        constraint["version"],
                        arch,
                        install.suites,
                        install.mergedusr,
                        False,
                    ))

    for i in range(0, ITERATION_MAX + 1):
        if not len(resolution_queue):
            break
        if i == ITERATION_MAX:
            fail("apt.install exhausted, please file a bug")

        (dependency_set_name, name, version, arch, suites, mergedusr, is_transitive_dependency) = resolution_queue.pop()

        mctx.report_progress("Resolving %s:%s" % (name, arch))

        # TODO: Flattening approach of resolving dependencies has to change.
        (package, dependencies, unmet_dependencies, warnings) = resolver.resolve_all(
            name = name,
            version = version,
            arch = arch,
            include_transitive = True,
            suites = suites,
        )

        if not package:
            suite_msg = " in suite(s) [%s]" % ", ".join(suites) if suites else ""
            version_str = "".join(version)
            fail(
                "\n\nUnable to locate package `%s` at version `%s` for %s%s. It may only exist for specific set of architectures or suites. \n" % (name, version_str, arch, suite_msg) +
                "   1 - Ensure that the package is available for the specified architecture. \n" +
                "   2 - Ensure that the specified version of the package is available for the specified architecture. \n" +
                "   3 - Ensure that an apt.sources_list is added for the specified architecture.\n" +
                "   4 - If using suite constraints, ensure the package exists in the specified suite(s).",
            )

        for warning in warnings:
            util.warning(mctx, warning)

        if len(unmet_dependencies):
            util.warning(
                mctx,
                "Following dependencies could not be resolved for %s: %s (dependency set %s)" % (
                    name,
                    ",".join([up[0] for up in unmet_dependencies]),
                    dependency_set_name,
                ),
            )

        # Key every package by the architecture we are resolving for, not by the
        # package's own `Architecture` field.
        # For arch-specific packages these are the same.
        # For `Architecture: all` packages this "expands" them into one entry per target architecture,
        # so each carries its own arch-specific dependency closure instead of a single frozen one shared across arches.
        # This solves the cases where an `Architecture: all` package depends on a per-architecture package
        # (e.g. bullseye ucf: https://packages.debian.org/bullseye/ucf).
        #
        # TODO:
        # Ensure following statements are true.
        #  1- Package was resolved from a source that module listed explicitly.
        #  2- Package resolution was skipped because some other module asked for this package.
        #  3- 1) is enforced even if 2) is the case.
        glock.add_package(package, arch)

        package_key = lockfile.package_key(package, arch)
        if not is_transitive_dependency:
            package_repo_roots[mergedusr][package_key] = True

        pkg_short_key = lockfile.short_package_key(package, arch)

        already_resolved[pkg_short_key] = True

        for dep in dependencies:
            glock.add_package(dep, arch)
            dep_key = lockfile.short_package_key(dep, arch)
            if dep_key not in already_resolved:
                resolution_queue.append((
                    None,
                    dep["Package"],
                    ("=", dep["Version"]),
                    arch,
                    suites,
                    mergedusr,
                    True,
                ))
            glock.add_package_dependency(package, dep, arch)

        # Add it to dependency set
        if dependency_set_name:
            dependency_set = dependency_sets.setdefault(dependency_set_name, {
                "sets": {},
            })
            arch_set = dependency_set["sets"].setdefault(arch, {})
            arch_set[pkg_short_key] = package["Version"]

    package_templates = []
    for mod in mctx.modules:
        for pt in mod.tags.package_template:
            if not mod.is_root:
                fail("apt.package_template can only be declared by the root module, but was declared in module '{}'.".format(mod.name))
            if pt.template and pt.template_file:
                fail("apt.package_template: exactly one of 'template' or 'template_file' must be specified, not both.")
            if not pt.template and not pt.template_file:
                fail("apt.package_template: either 'template' or 'template_file' must be specified.")

            if not pt.packages:
                fail("apt.package_template: 'packages' attribute must not be empty.")

            collision = check_template_variable_collision(pt.additional_variables)
            if collision:
                fail("apt.package_template: additional variable '{}' conflicts with built-in template variable.".format(collision))

            for ds in pt.dependency_sets:
                if ds not in dependency_sets:
                    fail("apt.package_template: unknown dependency_set '{}'. Available dependency sets: {}".format(
                        ds,
                        sorted(dependency_sets.keys()),
                    ))

            tmpl = pt.template if pt.template else mctx.read(pt.template_file)
            package_templates.append({
                "dependency_sets": pt.dependency_sets,
                "packages": pt.packages,
                "template": tmpl,
                "additional_variables": dict(pt.additional_variables),
            })

    # Generate a hub repo for every dependency set
    lock_content = glock.as_json()
    package_repo_modes = compute_package_repo_modes(glock.packages(), package_repo_roots)
    for depset_name in dependency_sets.keys():
        depset_mergedusr = dependency_set_mergedusr.get(depset_name, False)
        depset_templates = filter_package_templates(package_templates, depset_name)
        translate_dependency_set(
            name = depset_name,
            depset_name = depset_name,
            lock_content = lock_content,
            mergedusr = depset_mergedusr,
            package_templates = json.encode(depset_templates),
        )

    # Generate a repo per package which will be aliased by hub repo.
    for (package_key, package) in glock.packages().items():
        (suite, name, arch, version) = lockfile.parse_package_key(package_key)

        package_purl_str = package_purl(
            vendor = sources[suite]["vendor"],
            name = name,
            version = version,
            arch = arch,
            distro = sources[suite].get("distro", ""),
            sha256 = package["sha256"],
            file_name = package["urls"][0].split("/")[-1],
        )

        # Each package publishes its own file list in a leaf repo to avoid circular deps.
        # Storing these in a file instead of passing filemaps as attributes cuts down lockfile size considerably.
        deb_filemap(
            name = util.sanitize(package_key) + "_filemap",
            urls = package["urls"],
            sha256 = package["sha256"],
        )

        modes = package_repo_modes.get(package_key, {False: True})
        repo_variants = [(util.package_repo_name(package_key), False if False in modes else True)]
        if True in modes:
            repo_variants.append((util.package_repo_name(package_key, mergedusr = True), True))

        for (repo_name, mergedusr) in repo_variants:
            deb_import(
                name = repo_name,
                target_name = repo_name,
                urls = package["urls"],
                sha256 = package["sha256"],
                mergedusr = mergedusr,
                depends_on = package["depends_on"],
                # Dependency filemaps retain resolver order.
                dep_filemaps = [
                    "@" + util.sanitize(dep) + "_filemap//:filemap.json"
                    for dep in package["depends_on"]
                ],
                package_name = package["name"],
                purl = package_purl_str,
            )

    if not use_facts:
        for mod in mctx.modules:
            if not mod.is_root:
                continue

            if len(mod.tags.lock) > 1:
                fail("There can only be one apt.lock per module.")
            elif len(mod.tags.lock) == 1:
                lock = mod.tags.lock[0]
                lock_tmp = mctx.path("apt.lock.json")
                glock.write(lock_tmp)
                lockf_wksp = mctx.path(lock.into)
                mctx.execute(
                    ["cp", "-f", lock_tmp, lockf_wksp],
                )

    if use_facts:
        (cacheable_indices, cacheable_formats) = util.prune_uncacheable_facts(
            glock.facts(),
            formats,
            used_keys,
            snapshot_indices,
        )
        return mctx.extension_metadata(
            facts = {"indices": cacheable_indices, "formats": cacheable_formats},
        )

_doc = """
Module extension to create Debian repositories.

Create Debian repositories with packages "installed" in them and available
to use in Bazel.


Here's an example how to create a Debian repo:

```starlark
apt = use_extension("@rules_distroless//apt:extensions.bzl", "apt")
apt.sources_list(
    types = ["deb"],
    uris = [
        "https://snapshot.ubuntu.com/ubuntu/20240301T030400Z",
        "mirror+https://snapshot.ubuntu.com/ubuntu/20240301T030400Z"
    ],
    suites = ["noble", "noble-security", "noble-updates"],
    components = ["main"],
    architectures = ["all"]
)
apt.install(
    # dependency set isolates these installs into their own scope.
    dependency_set = "noble",
    suites = ["noble", "noble-security", "noble-updates"],
    packages = [
        "ncurses-base",
        "libncurses6",
        "tzdata",
        "coreutils:arm64",
        "libstdc++6:i386"
    ]
)
```


`apt.install` generates a package repository for each package and architecture
combination in the form of `@<TARGET_RELEASE>_<PKG_NAME>_<PKG_ARCH>`.

Each `<PACKAGE>/<ARCH>` has two targets that match the usual structure of a
Debian package: `data` and `control`.

You can use the package like so: `@<REPO>//<PACKAGE>/<ARCH>:<TARGET>`.

E.g. for the previous example, you could use `@bullseye//perl/amd64:data`.

### Lockfiles

As mentioned, the macro can be used without a lock because the lock will be
generated internally on-demand. However, this comes with the cost of
performing a new package resolution on repository cache misses.

The lockfile can be generated by running `bazel run @bullseye//:lock`. This
will generate a `.lock.json` file of the same name and in the same path as
the YAML `manifest` file.

If you explicitly want to run without a lock and avoid the warning messages
set the `nolock` argument to `True`.

### Best Practice: use snapshot archive URLs

While we strongly encourage users to check in the generated lockfile, it's
not always possible because Debian repositories are rolling by default.
Therefore, a lockfile generated today might not work later if the upstream
repository removes or publishes a new version of a package.

To avoid this problems and increase the reproducibility it's recommended to
avoid using normal Debian mirrors and use snapshot archives instead.

Snapshot archives provide a way to access Debian package mirrors at a point
in time. Basically, it's a "wayback machine" that allows access to (almost)
all past and current packages based on dates and version numbers.

Debian has had snapshot archives for [10+
years](https://lists.debian.org/debian-announce/2010/msg00002.html). Ubuntu
began providing a similar service recently and has packages available since
March 1st 2023.

To use this services simply use a snapshot URL in the manifest. Here's two
examples showing how to do this for Debian and Ubuntu:
  * [/examples/debian_snapshot](https://github.com/bazel-contrib/rules_distroless/tree/main/examples/debian_snapshot)
  * [/examples/ubuntu_snapshot](https://github.com/bazel-contrib/rules_distroless/tree/main/examples/ubuntu_snapshot)

For more infomation, please check https://snapshot.debian.org and/or
https://snapshot.ubuntu.com.

### GPG / OpenPGP Signature Verification

`rules_distroless` supports verifying the cryptographic OpenPGP signatures on repository
indices (`InRelease` or `Release` + `Release.gpg`) before downloading package indexes.

You can specify keyring files using `gpg_keys`:

```starlark
apt.sources_list(
    architectures = ["amd64", "arm64"],
    components = ["main"],
    gpg_keys = ["//keys:debian-archive-keyring.gpg"],
    suites = ["bookworm"],
    types = ["deb"],
    uris = ["https://deb.debian.org/debian"],
)
```

The extension auto-detects `gpgv` or `sqv` (Sequoia PGP) on `PATH`:
- Verifies `InRelease` clearsigned files (or `Release.gpg` detached signatures).
- Extracts the verified `SHA256:` checksum table for package index files (`Packages.xz`, `Packages.gz`).
- Passes SHA256 hashes to Bazel download actions to guarantee end-to-end repository integrity.

> **Keyring Formats**: Both binary OpenPGP keyrings (`.gpg` / `.kbx`) and ASCII-armored
> keyrings (`.asc`) are supported. When using `gpgv`, ASCII-armored keyrings are
> automatically converted to binary format using `gpg --dearmor` if needed.

> **Valid-Until & Expiration Notice**: `Valid-Until` timestamps in `Release` files are
> intentionally not enforced. Bazel's execution model is hermetic (no host clock in Starlark),
> snapshot archives have expired dates by definition, and wall-clock enforcement would cause
> reproducible builds to spontaneously fail ("time bombs") when evaluated in the future.
>
> **Security Implication**: Snapshot repositories (`snapshot.debian.org`, `snapshot.ubuntu.com`)
> are immutably tied to a point-in-time snapshot, mitigating rollback and freeze attacks.
> However, for rolling suites (such as `deb.debian.org/debian bookworm`), an active network
> attacker or compromised mirror could theoretically serve a stale-but-validly-signed `Release`
> file without being detected by `rules_distroless`. Users requiring protection against freeze
> attacks should use snapshot archive URLs.

If you are using an unsigned internal repository or do not wish to verify signatures,
you must explicitly opt in with `allow_unsigned = True`:

```starlark
apt.sources_list(
    allow_unsigned = True,
    architectures = ["amd64"],
    components = ["main"],
    suites = ["custom"],
    types = ["deb"],
    uris = ["https://internal.repo.corp.example.com"],
)
```

### Package URLs (PURLs)

Every package repository exposes a `:package_metadata` target carrying the
package's [PURL](https://github.com/package-url/purl-spec), e.g.
`pkg:deb/debian/bash@5.1-2?arch=amd64&distro=bookworm`.

The PURL namespace (the vendor) is derived from the `Origin` field of the
suite's `Release`/`InRelease` file, lowercased and with whitespace replaced by
`-`: `Debian` for Debian mirrors and snapshots, `Ubuntu` for Ubuntu. Official
sub-archives whose `Origin` differs from their distribution are mapped back to
it (`Debian Backports` becomes `debian`). The `distro` qualifier is the Release
`Codename` (e.g. `bookworm`, `noble`, `bookworm-security`), falling back to the
suite name. For sources with `allow_unsigned = True`, the `Release` file is
downloaded without verification for this purpose.

Set `vendor` on `apt.sources_list` to override the derived vendor; this is
required for repositories that do not serve an `Origin` field. SBOM tools
conventionally use the distribution a package belongs to as the vendor, so for
third-party repositories layered on a distribution (Docker, PPAs, ...) the base
distribution (`debian`, `ubuntu`) is usually the right explicit value.

The root module can require derived vendors to be `debian` or `ubuntu`, so that
third-party repositories (whose `Origin` is their own name) must declare their
vendor explicitly:

```starlark
apt.settings(strict_vendor = True)
```
"""

sources_list = tag_class(
    attrs = {
        "allow_unsigned": attr.bool(
            default = False,
            doc = "Allow unverified/unsigned repository indices without GPG keys.",
        ),
        "architectures": attr.string_list(),
        "components": attr.string_list(),
        "gpg_keys": attr.label_list(
            allow_files = True,
            doc = "Optional list of GPG/OpenPGP keyring files (.gpg or .asc) for repository signature verification.",
        ),
        "sources": attr.string_list(
            # mandatory = True,
        ),
        "suites": attr.string_list(),
        "types": attr.string_list(),
        "uris": attr.string_list(),
        "vendor": attr.string(
            doc = """PURL namespace (vendor) for packages from this source, e.g. `debian` or `ubuntu`.

When unset, the vendor is derived from the `Origin` field of the suite's `Release`/`InRelease` file (lowercased, whitespace replaced by `-`).
See `apt.settings(strict_vendor = True)` to restrict derived vendors to `debian` and `ubuntu`.""",
        ),
    },
)

install = tag_class(
    attrs = {
        "packages": attr.string_list(
            mandatory = True,
            allow_empty = False,
        ),
        "dependency_set": attr.string(),
        "suites": attr.string_list(),
        "include_transitive": attr.bool(default = True),
        "mergedusr": attr.bool(default = False),
    },
)

lock = tag_class(
    attrs = {
        "into": attr.label(
            mandatory = True,
        ),
    },
)

settings = tag_class(
    doc = """Global settings for the `apt` extension. This tag can only be declared by the root module.""",
    attrs = {
        "strict_vendor": attr.bool(
            default = False,
            doc = """When `True`, a PURL vendor derived from a Release `Origin` must be `debian` or `ubuntu`;
sources with any other `Origin` must set `vendor` explicitly on their `apt.sources_list`.""",
        ),
    },
)

package_template = tag_class(
    doc = """Configures a custom BUILD file template for packages matching specific name patterns.

This tag can only be declared by the root module. Templates are evaluated in declaration order;
the first matching template applies. Place specific package patterns before broader wildcards.

Target Contract:
The template is rendered into each architecture subpackage (`//<package>/<arch>/BUILD.bazel`).
Custom templates must define the following public targets so the package root's multi-platform aliases and hub repo targets function correctly:
  * `:data` (alias or target pointing to `{data_targets}`, with `visibility = ["//visibility:public"]`)
  * `:control` (alias or target pointing to `{control_targets}`, with `visibility = ["//visibility:public"]`)
  * `:{target_name}` (target representing the package for this architecture, with `visibility = ["//visibility:public"]`, referenced by the root package target `//<package>` and hub repo `:packages` target). While the default template uses a `filegroup(srcs = {deps} + [":data"])`, custom templates may use other rules or omit transitive `{deps}` (e.g. for `include_transitive = False`).

Template Syntax & Rules:
  * Root module references: Because templates render inside external hub repos (`@<depset_name>`), rules or files loaded from the root workspace must use the canonical repository prefix `@@//` (e.g. `load("@@//:custom_rule.bzl", "my_rule")`).
  * Brace escaping: Because Python-style `str.format()` is used, literal braces in templates (such as `{}` in comments or Starlark dictionaries) must be escaped by doubling them as `{{` and `}}`.
  * Quoting conventions: Built-in label variables (`{data_targets}`, `{control_targets}`, `{src}`) already include double quotes (e.g. `actual = {data_targets}`). String metadata (`{name}`, `{version}`, `{suite}`, `{arch}`, `{target_name}`, `{sha256}`, `{repo_name}`) and `additional_variables` do not (e.g. `package_name = "{name}"`). List variables (`{deps}`, `{urls}`) format as Starlark lists (e.g. `srcs = {deps} + [":data"]`).

Built-in variables available for formatting:
  * `{target_name}`: Target architecture name (e.g. 'amd64').
  * `{name}`: Package name (raw string).
  * `{version}`: Package version (raw string).
  * `{suite}`: Distribution suite (e.g. 'bookworm') (raw string).
  * `{arch}`: Package architecture (raw string).
  * `{deps}`: List of direct dependencies formatted as labels.
  * `{data_targets}`: Label pointing to the package data archive (quoted).
  * `{control_targets}`: Label pointing to the package control archive (quoted).
  * `{src}`: Label pointing to the package data archive (quoted, alias for `{data_targets}`).
  * `{repo_name}`: Generated repository name for the package (raw string).
  * `{urls}`: List of package download URLs.
  * `{sha256}`: SHA256 checksum of the package archive (raw string).

For reference on the standard structure, see the default template at
`//apt/private:package.BUILD.tmpl` (https://github.com/bazel-contrib/rules_distroless/blob/main/apt/private/package.BUILD.tmpl).
""",
    attrs = {
        "dependency_sets": attr.string_list(
            doc = "List of dependency set names this template applies to. If empty, applies to all dependency sets.",
            default = [],
        ),
        "packages": attr.string_list(
            doc = "List of package names or glob patterns (e.g. ['nvidia-*', 'libc6', '*']) this template applies to.",
            default = ["*"],
        ),
        "template": attr.string(
            doc = "Inline template string for the package BUILD file. Must define ':data', ':control', and ':{target_name}' targets. Literal braces '{' and '}' must be escaped as '{{' and '}}'.",
        ),
        "template_file": attr.label(
            doc = "Template file for the package BUILD file. Must define ':data', ':control', and ':{target_name}' targets. Literal braces '{' and '}' must be escaped as '{{' and '}}'.",
            allow_single_file = True,
        ),
        "additional_variables": attr.string_dict(
            doc = "Additional variables to pass into template formatting. Must not conflict with built-in template variables (e.g. 'name', 'version', 'suite', 'arch', 'deps', 'src', 'repo_name', 'target_name', 'data_targets', 'control_targets', 'urls', 'sha256').",
            default = {},
        ),
    },
)

apt = module_extension(
    doc = _doc,
    implementation = _distroless_extension,
    tag_classes = {
        "install": install,
        "sources_list": sources_list,
        "lock": lock,
        "package_template": package_template,
        "settings": settings,
    },
)
