"""Inspect Debian data archives and select members for extraction."""

load("@bazel_lib//lib:repo_utils.bzl", "repo_utils")
load("@bazel_lib//lib:strings.bzl", "chr")

# bsdtar renders nonprintable bytes using C escapes or three octal digits.
_LISTING_ESCAPES = {
    "a": "\007",
    "b": "\010",
    "f": "\014",
    "n": "\n",
    "r": "\r",
    "t": "\t",
    "v": "\013",
    "\\": "\\",
}

def archive_listed_path(path):
    """Decodes a pathname from a bsdtar listing.

    Args:
        path: A member or link target as printed by bsdtar.

    Returns:
        The original pathname bytes.
    """
    if "\\" not in path:
        return path

    parts = []
    next_index = 0
    for i in range(len(path)):
        if i < next_index:
            continue
        if path[i] != "\\":
            parts.append(path[i])
            continue

        escape = path[i + 1:i + 2]
        if escape in _LISTING_ESCAPES:
            parts.append(_LISTING_ESCAPES[escape])
            next_index = i + 2
        else:
            parts.append(chr(int(path[i + 1:i + 4], 8)))
            next_index = i + 4
    return "".join(parts)

# Repository rules run before toolchain resolution. Use the same pinned
# binary tar.bzl makes available for the repository host.
def host_bsdtar(rctx):
    platform = repo_utils.platform(rctx)
    binary = "tar.exe" if platform.startswith("windows_") else "tar"
    return rctx.path(Label("@bsd_tar_toolchains_{}//:{}".format(platform, binary)))

def data_archive(rctx, directory = "."):
    archives = [path for path in rctx.path(directory).readdir() if path.basename.startswith("data.tar")]
    if len(archives) != 1:
        fail("expected one data archive, found: %s" % archives)
    return archives[0]

def _read_link_target(line, member, delimiter):
    _, separator, target = line.partition(" " + member + delimiter)
    if not separator:
        fail("failed to read archive link target for %s: %s" % (member, line))
    return archive_listed_path(target)

def read_archive_members(rctx, tar, archive):
    """Reads non-directory members and link targets in archive order.

    Args:
        rctx: Repository context used to run bsdtar.
        tar: Path to the host bsdtar binary.
        archive: Path to the archive.

    Returns:
        Tuples of (path, symlink target, hardlink target), with absent targets set to None.
    """
    result = rctx.execute([tar, "-tvf", archive])
    if result.return_code:
        fail("failed to inspect %s: %s" % (archive, result.stderr))
    listing = result.stdout.splitlines()

    names = None
    if any([line.startswith("h") for line in listing]):
        # The verbose listing appends " link to " and the target to each
        # hardlink name. The plain listing gives the exact name in archive order.
        result = rctx.execute([tar, "-tf", archive])
        if result.return_code:
            fail("failed to list %s: %s" % (archive, result.stderr))
        names = result.stdout.splitlines()
        if len(names) != len(listing):
            fail("archive listings for %s have different entry counts" % archive)

    members = []
    for i, line in enumerate(listing):
        if line.endswith("/"):
            continue

        symlink_target = None
        hardlink_target = None
        if names != None:
            name = names[i]
            if line.startswith("h"):
                hardlink_target = _read_link_target(line, name, " link to ")
            elif line.startswith("l"):
                symlink_target = _read_link_target(line, name, " -> ")
        else:
            name = line[line.find(" ./") + 1:]
            if line.startswith("l"):
                name, _, target = name.partition(" -> ")
                symlink_target = archive_listed_path(target)

        path = archive_listed_path(name).removeprefix("./")
        members.append((path, symlink_target, hardlink_target))
    return members

def _archive_member_pattern(path):
    metacharacters = "\\*?[]^$"
    return "".join(["\\" + char if char in metacharacters else char for char in path.elems()])

def archive_member_patterns(members):
    """Formats literal member names for bsdtar's --null -T options.

    Args:
        members: Archive member paths to match literally.

    Returns:
        NUL-terminated patterns for bsdtar's member list.
    """
    return "\0".join([_archive_member_pattern(member) for member in members] + [""])

def _hardlink_key(path):
    # Hardlink targets are relative to the archive root and may spell a path
    # with extra slashes or dot components. Preserve absolute paths and '..'.
    prefix = "/" if path.startswith("/") else ""
    return prefix + "/".join([part for part in path.split("/") if part and part != "."])

def archive_hardlink_targets(members, hardlinks):
    """Finds extra members needed by the selected hardlinks.

    Args:
        members: Selected member paths.
        hardlinks: (member, target) path pairs in archive order.

    Returns:
        Target paths that must be extracted alongside the selected members.
    """
    if not hardlinks:
        return []

    required = {_hardlink_key(member): None for member in members}
    targets = []

    # bsdtar needs each hardlink's target to have been extracted already.
    # Walk backwards so chains pull in every earlier entry.
    for member, target in reversed(hardlinks):
        if _hardlink_key(member) in required:
            key = _hardlink_key(target)
            if key not in required:
                required[key] = None
                targets.append(target)

    return targets
