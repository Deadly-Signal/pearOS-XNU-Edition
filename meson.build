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
