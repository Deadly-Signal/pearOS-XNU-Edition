project(
    'pearos-qemu-smoke',
    'c',
    version: '0.0.1',
    license: 'MIT',
    meson_version: '>=1.3.0',
)

# This is deliberately a separate meson project: it builds a freestanding
# aarch64 payload with clang/lld, not a host executable. The main project's
# build must not depend on QEMU being installed.

clang = find_program('clang')

hello_elf = custom_target(
    'hello-elf',
    input: ['start.S', 'hello.c'],
    output: 'hello.elf',
    command: [
        clang,
        '-target', 'aarch64-none-elf',
        '-ffreestanding',
        '-nostdlib',
        '-fno-stack-protector',
        '-fno-builtin',
        '-O2',
        '-fuse-ld=lld',
        '-Wl,-T,' + (meson.current_source_dir() / 'linker.ld'),
        '-Wl,-e,_start',
        '-Wl,--build-id=none',
        '-Wl,--no-dynamic-linker',
        '-o', '@OUTPUT@',
        '@INPUT@',
    ],
    build_by_default: true,
    install: false,
)

run_smoke = find_program('run-smoke.sh')

test(
    'qemu-smoke',
    run_smoke,
    args: [hello_elf.full_path()],
    timeout: 30,
)
