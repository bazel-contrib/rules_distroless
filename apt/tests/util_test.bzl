"unit tests for apt utility functions"

load("@bazel_skylib//lib:unittest.bzl", "asserts", "unittest")
load("//apt/private:deb_archive.bzl", "archive_hardlink_targets", "archive_listed_path", "archive_member_patterns")
load("//apt/private:util.bzl", "util")

_TEST_SUITE_PREFIX = "util/"

def _glob_match_test(ctx):
    env = unittest.begin(ctx)

    # Universal wildcard
    asserts.true(env, util.glob_match("*", "anything"))
    asserts.true(env, util.glob_match("*", ""))
    asserts.true(env, util.glob_match("*", "libc6"))

    # Exact matches
    asserts.true(env, util.glob_match("libc6", "libc6"))
    asserts.false(env, util.glob_match("libc6", "libc6-dev"))
    asserts.false(env, util.glob_match("libc6", "libm"))
    asserts.true(env, util.glob_match("", ""))
    asserts.false(env, util.glob_match("", "foo"))

    # Prefix match
    asserts.true(env, util.glob_match("nvidia-*", "nvidia-driver"))
    asserts.true(env, util.glob_match("nvidia-*", "nvidia-smi"))
    asserts.true(env, util.glob_match("nvidia-*", "nvidia-"))
    asserts.false(env, util.glob_match("nvidia-*", "libnvidia-driver"))
    asserts.false(env, util.glob_match("nvidia-*", "nvid"))

    # Suffix match
    asserts.true(env, util.glob_match("*-dev", "libc6-dev"))
    asserts.true(env, util.glob_match("*-dev", "libssl-dev"))
    asserts.true(env, util.glob_match("*-dev", "-dev"))
    asserts.false(env, util.glob_match("*-dev", "libc6-dev-doc"))
    asserts.false(env, util.glob_match("*-dev", "dev"))

    # Middle wildcard
    asserts.true(env, util.glob_match("lib*-dev", "libc6-dev"))
    asserts.true(env, util.glob_match("lib*-dev", "libssl-dev"))
    asserts.true(env, util.glob_match("lib*-dev", "lib-dev"))
    asserts.false(env, util.glob_match("lib*-dev", "libc6"))
    asserts.false(env, util.glob_match("lib*-dev", "libssl-dbg"))

    # Multiple wildcards
    asserts.true(env, util.glob_match("*foo*bar*", "1foo2bar3"))
    asserts.true(env, util.glob_match("*foo*bar*", "foobar"))
    asserts.false(env, util.glob_match("*foo*bar*", "barfoo"))
    asserts.false(env, util.glob_match("*foo*bar*", "foo"))

    return unittest.end(env)

glob_match_test = unittest.make(_glob_match_test)

def _archive_member_paths_test(ctx):
    env = unittest.begin(ctx)

    asserts.equals(env, "usr/lib/libfoo.so", archive_listed_path("usr/lib/libfoo.so"))
    asserts.equals(
        env,
        "usr/share/café[1]\twith\nnewline",
        archive_listed_path(r"usr/share/caf\303\251[1]\twith\nnewline"),
    )
    asserts.equals(env, r"literal\n", archive_listed_path(r"literal\\n"))
    asserts.equals(
        env,
        r"\^usr/share/payload\[1\]\*\?\\\$" + "\0usr/lib/libfoo.so\0",
        archive_member_patterns([r"^usr/share/payload[1]*?\$", "usr/lib/libfoo.so"]),
    )

    return unittest.end(env)

archive_member_paths_test = unittest.make(_archive_member_paths_test)

def _archive_hardlinks_test(ctx):
    env = unittest.begin(ctx)
    hardlinks = [
        ("./usr/share/middle", "./usr/share/payload[1]"),
        ("./usr/include/unrelated.h", "./usr/share/unrelated"),
        ("./usr/include/alias.h", "./usr//share/./middle"),
    ]
    cases = [
        ("unrelated member", ["usr/include/plain.h"], []),
        ("chained targets", ["usr/include/alias.h"], ["./usr//share/./middle", "./usr/share/payload[1]"]),
        ("selected backing file", ["usr/include/alias.h", "usr/share/payload[1]"], ["./usr//share/./middle"]),
    ]

    for description, members, expected in cases:
        asserts.equals(env, expected, archive_hardlink_targets(members, hardlinks), description)

    return unittest.end(env)

archive_hardlinks_test = unittest.make(_archive_hardlinks_test)

def util_tests():
    glob_match_test(name = _TEST_SUITE_PREFIX + "glob_match")
    archive_member_paths_test(name = _TEST_SUITE_PREFIX + "archive_member_paths")
    archive_hardlinks_test(name = _TEST_SUITE_PREFIX + "archive_hardlinks")
