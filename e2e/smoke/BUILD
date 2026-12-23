load("@bazel_lib//lib:diff_test.bzl", "diff_test")
load("@bazel_lib//lib:transitions.bzl", "platform_transition_filegroup")
load("@bazel_skylib//rules:build_test.bzl", "build_test")
load("@bazel_skylib//rules:write_file.bzl", "write_file")
load("@container_structure_test//:defs.bzl", "container_structure_test")
load("@resolved_packages//:resolved_packages.bzl", "RESOLVED_PACKAGES")
load("@rules_distroless//distroless:defs.bzl", "cacerts", "group", "passwd")
load("@rules_oci//oci:defs.bzl", "oci_image", "oci_load")
load("@tar.bzl", "tar")

exports_files([
    "custom_package.BUILD.tmpl",
    "custom_package_rule.bzl",
])

COMPATIBLE_WITH = select({
    "@platforms//cpu:x86_64": ["@platforms//cpu:x86_64"],
    "@platforms//cpu:arm64": ["@platforms//cpu:arm64"],
}) + [
    "@platforms//os:linux",
]

passwd(
    name = "passwd",
    entries = [
        {
            "uid": 0,
            "gid": 0,
            "home": "/root",
            "shell": "/bin/bash",
            "username": "r00t",
        },
        {
            "uid": 100,
            "gid": 65534,
            "home": "/home/_apt",
            "shell": "/usr/sbin/nologin",
            "username": "_apt",
        },
    ],
)

group(
    name = "group",
    entries = [
        {
            "name": "root",
            "gid": 0,
        },
        {
            "name": "_apt",
            "gid": 65534,
        },
    ],
)

tar(
    name = "sh",
    mtree = [
        # needed as dpkg assumes sh is installed in a typical debian installation.
        "./bin/sh type=link link=/bin/bash",
    ],
)

cacerts(
    name = "cacerts",
    package = "@bullseye//ca-certificates:data",
    target_compatible_with = COMPATIBLE_WITH,
)

oci_image(
    name = "image",
    architecture = select({
        "@platforms//cpu:arm64": "arm64",
        "@platforms//cpu:x86_64": "amd64",
    }),
    env = {
        # Required to use the SSL certs from `cacerts()`
        "SSL_CERT_FILE": "/etc/ssl/certs/ca-certificates.crt",
    },
    os = "linux",
    # NOTE: this is needed because, otherwise, bazel test //... fails, even
    # when container_structure_test already has target_compatible_with.
    # See 136
    target_compatible_with = COMPATIBLE_WITH,
    tars = [
        # This target contains all the installed packages.
        "@bullseye//:flat",
        ":sh",
        ":passwd",
        ":group",
        ":cacerts",
    ],
)

platform(
    name = "linux_arm64",
    constraint_values = [
        "@platforms//os:linux",
        "@platforms//cpu:arm64",
    ],
)

platform(
    name = "linux_amd64",
    constraint_values = [
        "@platforms//os:linux",
        "@platforms//cpu:x86_64",
    ],
)

platform_transition_filegroup(
    name = "image_platform",
    srcs = [":image"],
    target_platform = select({
        "@platforms//cpu:arm64": ":linux_arm64",
        "@platforms//cpu:x86_64": ":linux_amd64",
    }),
)

oci_load(
    name = "tarball",
    image = ":image_platform",
    repo_tags = [
        "distroless/test:latest",
    ],
    # NOTE: this is needed because, otherwise, bazel test //... fails, even
    # when container_structure_test already has target_compatible_with.
    # See 136
    target_compatible_with = COMPATIBLE_WITH,
)

build_test(
    name = "smoke_build_test",
    targets = [
        ":image_platform",
        ":tarball",
    ],
)

container_structure_test(
    name = "structure_test",
    configs = select({
        "@platforms//cpu:arm64": ["test_linux_arm64.yaml"],
        "@platforms//cpu:x86_64": ["test_linux_amd64.yaml"],
    }),
    image = ":image_platform",
    tags = [
        "requires-docker",
    ],
    target_compatible_with = COMPATIBLE_WITH,
)

build_test(
    name = "custom_package_template_test",
    target_compatible_with = COMPATIBLE_WITH,
    targets = [
        "@bullseye//tzdata",
    ],
)

# For every resolved package, print its name and architecture from the control
# archive if the paired data archive ships that package's documentation.
[
    genrule(
        name = "resolved_packages_%s_actual" % arch,
        srcs = [
            label
            for package in packages
            for label in (
                package.control,
                package.data,
            )
        ],
        outs = ["resolved_packages_%s.actual" % arch],
        cmd = """
set -- %s
while [ $$# -gt 0 ]; do
    control=$$($(BSDTAR_BIN) -xOf "$$1" ./control)
    name=$$(sed -n 's/^Package: //p' <<< "$$control")
    architecture=$$(sed -n 's/^Architecture: //p' <<< "$$control")
    $(BSDTAR_BIN) -tf "$$2" > $@.files
    grep -Eq "^[.]/usr/share/doc/$$name(/|$$)" $@.files
    echo "$$name $$architecture"
    shift 2
done | LC_ALL=C sort > $@
rm $@.files
""" % " ".join([
            "$(execpath %s) $(execpath %s)" % (
                package.control,
                package.data,
            )
            for package in packages
        ]),
        toolchains = ["@bsd_tar_toolchains//:resolved_toolchain"],
    )
    for arch, packages in RESOLVED_PACKAGES.items()
]

# Only libncurses6 and ncurses-base are requested; the rest are transitive.
[
    write_file(
        name = "resolved_packages_%s_expected" % arch,
        out = "resolved_packages_%s.expected" % arch,
        content = [
            "gcc-10-base %s" % arch,
            "libc6 %s" % arch,
            "libcrypt1 %s" % arch,
            "libgcc-s1 %s" % arch,
            "libncurses6 %s" % arch,
            "libtinfo6 %s" % arch,
            "ncurses-base all",
            "",
        ],
    )
    for arch in RESOLVED_PACKAGES
]

[
    diff_test(
        name = "resolved_packages_%s_test" % arch,
        file1 = ":resolved_packages_%s_actual" % arch,
        file2 = ":resolved_packages_%s_expected" % arch,
    )
    for arch in ("amd64", "arm64")
]
