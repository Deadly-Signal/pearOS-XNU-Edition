pearfb_client_inc = include_directories('../include', '.')

pearfb_client_lib = static_library(
    'pearframebuffer-client',
    'pear_framebuffer_client.c',
    include_directories: pearfb_client_inc,
    install: false,
)

pearfb_client_test = executable(
    'test-pearframebuffer-client',
    'tests/test_client.c',
    'pear_framebuffer_client.c',
    include_directories: pearfb_client_inc,
)
test('pearframebuffer-client', pearfb_client_test)
