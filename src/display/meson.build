pearfb_client_inc = include_directories(
    '../include',
    '.',
)
xnu_external_inc = include_directories(
    '../../xnu/EXTERNAL_HEADERS',
    is_system: true,
)

pearfb_client_lib = static_library(
    'pearframebuffer-client',
    'pear_framebuffer_client.c',
    'pear_hid_client.c',
    include_directories: [pearfb_client_inc, xnu_external_inc],
    install: false,
)

pearfb_client_test = executable(
    'test-pearframebuffer-client',
    'tests/test_client.c',
    'pear_framebuffer_client.c',
    'pear_hid_client.c',
    include_directories: [pearfb_client_inc, xnu_external_inc],
)
test('pearframebuffer-client', pearfb_client_test)
