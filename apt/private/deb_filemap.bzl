"""A repository that exposes a single package's file list as a file.

Useful for dependents to build a file -> package filemap to resolve symlinks.
Using a file instead of raw JSON-encoded attrs saves significant space in MODULE.bazel.lock files.
This is a separate repository to avoid dependency cycle issues, which Debian package graphs allow.
"""

load(":deb_archive.bzl", "archive_listed_path", "data_archive", "host_bsdtar")

def _deb_filemap_impl(rctx):
    # Contents indexes describe entire distributions and may be absent from
    # third-party repositories. Inspect the exact pinned package on demand.
    rctx.download_and_extract(url = rctx.attr.urls, sha256 = rctx.attr.sha256, output = "_archive")
    result = rctx.execute([host_bsdtar(rctx), "-tf", data_archive(rctx, "_archive")])
    if result.return_code:
        fail("failed to list package files: %s" % result.stderr)
    rctx.delete("_archive")
    files = [
        archive_listed_path(path).removeprefix("./")
        for path in result.stdout.splitlines()
        if not path.endswith("/")
    ]

    # Keep the filename bytes intact on Bazel 7, which otherwise re-encodes them.
    rctx.file("filemap.json", json.encode(files), legacy_utf8 = False)
    rctx.file("BUILD.bazel", 'exports_files(["filemap.json"], visibility = ["//visibility:public"])\n')

deb_filemap = repository_rule(
    implementation = _deb_filemap_impl,
    attrs = {
        "urls": attr.string_list(mandatory = True, allow_empty = False),
        "sha256": attr.string(mandatory = True),
    },
)
