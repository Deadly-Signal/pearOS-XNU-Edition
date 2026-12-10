pearos_inc = include_directories('include')

pearos_lib = library(
    'pearos',
    'pearos.c',
    include_directories: pearos_inc,
    install: true,
)

pearos_dep = declare_dependency(
    link_with: pearos_lib,
    include_directories: pearos_inc,
)
