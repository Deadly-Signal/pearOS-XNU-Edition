# pearBoot is a cargo subproject. Meson drives it as an optional target: the
# loader embeds a built kernel, so it is only built when a kernel artifact and
# the cargo toolchain are both available. Host tests of the pure core use
# scripts/test-pearboot.sh (cargo test on the host target), not meson.

cargo = find_program('cargo', required: false)
kernel = get_option('pearboot_kernel')
pearboot_enabled = get_option('pearboot')

if pearboot_enabled and cargo.found() and kernel != ''
    pearboot_efi = custom_target(
        'pearboot.efi',
        output: 'pearboot.efi',
        command: [
            find_program('bash'),
            meson.current_source_dir() / 'build.sh',
            '@OUTPUT@',
            kernel,
            cargo.full_path(),
            meson.current_build_dir(),
        ],
        build_by_default: true,
        install: false,
    )
endif
