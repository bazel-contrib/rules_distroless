"Export selected files from a Debian package"

load("@aspect_bazel_lib//lib:tar.bzl", tar = "tar_lib")
load(":deb_archive.bzl", "archive_member_patterns")

TAR_TOOLCHAIN_TYPE = tar.toolchain_type
_COREUTILS_TOOLCHAIN_TYPE = "@bazel_lib//lib:coreutils_toolchain_type"

def _output_member(output):
    return output.short_path[len(output.owner.repo_name) + 4:]

def _deb_export_impl(ctx):
    bsdtar = ctx.toolchains[TAR_TOOLCHAIN_TYPE]

    # foreign_symlinks maps labels to JSON-encoded output indices for Bazel 7.0.0 compatibility.
    for (target, indices_json) in ctx.attr.foreign_symlinks.items():
        indices = json.decode(indices_json)
        for i in indices:
            ctx.actions.symlink(
                output = ctx.outputs.symlink_outs[i],
                target_file = target[DefaultInfo].files.to_list()[0],
            )

    if ctx.outputs.outs:
        first_output = ctx.outputs.outs[0]
        repo_name = first_output.owner.repo_name
        output_dir = first_output.path[:first_output.path.find(repo_name) + len(repo_name)]
        args = ctx.actions.args()
        executable = bsdtar.tarinfo.binary
        tools = []
        output_members = [_output_member(out) for out in ctx.outputs.outs]
        patterns_file = ctx.actions.declare_file(ctx.label.name + ".patterns")
        ctx.actions.write(patterns_file, archive_member_patterns(output_members + ctx.attr.extra_hardlink_targets))

        # Bazel needs foreign symlink outputs in the sandbox to track
        # extracted symlinks that point to them.
        inputs = ctx.files.srcs + ctx.outputs.symlink_outs + [patterns_file]
        if ctx.attr.extra_hardlink_targets:
            coreutils = ctx.toolchains[_COREUTILS_TOOLCHAIN_TYPE]
            executable = ctx.executable._deb_export_sh
            tools = [
                bsdtar.default.files,
                coreutils.default.files,
            ]
            output_members_file = ctx.actions.declare_file(ctx.label.name + ".members")
            ctx.actions.write(output_members_file, "\0".join(output_members + [""]))
            inputs.append(output_members_file)

            args.add(bsdtar.tarinfo.binary)
            args.add(coreutils.coreutils_info.bin)
            args.add(ctx.files.srcs[0])
            args.add(output_dir)
            args.add(patterns_file)
            args.add(output_members_file)
        else:
            args.add("-xf")
            args.add_all(ctx.files.srcs)
            args.add("-C")
            args.add(output_dir)
            args.add("--null")
            args.add("-T")
            args.add(patterns_file)
        ctx.actions.run(
            executable = executable,
            inputs = inputs,
            outputs = ctx.outputs.outs,
            tools = tools,
            arguments = [args],
            mnemonic = "Unpack",
            toolchain = TAR_TOOLCHAIN_TYPE,
        )

    return DefaultInfo(
        files = depset(
            ctx.outputs.outs +
            ctx.outputs.symlink_outs +
            ctx.files.foreign_symlinks,
        ),
    )

deb_export = rule(
    implementation = _deb_export_impl,
    attrs = {
        "srcs": attr.label_list(allow_files = True),
        # mapping of foreign label -> symlink_outs index (label_keyed for Bazel 7.0 compat)
        "foreign_symlinks": attr.label_keyed_string_dict(allow_files = True),
        "symlink_outs": attr.output_list(),
        "outs": attr.output_list(),
        "extra_hardlink_targets": attr.string_list(doc = "Hardlink targets required during extraction beyond the declared outputs."),
        "_deb_export_sh": attr.label(
            allow_single_file = True,
            executable = True,
            cfg = "exec",
            default = ":deb_export.sh",
        ),
    },
    toolchains = [
        TAR_TOOLCHAIN_TYPE,
        _COREUTILS_TOOLCHAIN_TYPE,
    ],
)
