project(
    'pearos-xnu-edition',
    'c',
    version: '0.0.1',
    license: 'MIT',
    meson_version: '>=1.3.0',
    default_options: [
        'c_std=c11',
        'warning_level=3',
        'default_library=static',
    ],
)

add_project_arguments('-D_POSIX_C_SOURCE=200809L', language: 'c')

subdir('src')

# The decoder lives in the XNU submodule. Keep userspace-only checkouts
# buildable, but exercise the real kernel decoder whenever XNU is present.
fs = import('fs')
if fs.is_file('xnu/osfmk/i386/pear_ps2_keymap.h')
    ps2_keymap_test = executable(
        'test-ps2-keymap',
        'tests/test_ps2_keymap.c',
        native: true,
    )
    test('ps2-keymap', ps2_keymap_test)
endif

svga2_geometry_test = executable(
    'test-svga2-geometry',
    'tests/test_svga2_geometry.c',
    native: true,
)
test('svga2-geometry', svga2_geometry_test)

subdir('tests/mapkit')
