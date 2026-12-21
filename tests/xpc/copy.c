/* Guest regression for the staged libSystem/libxpc implementation. */
typedef unsigned long size_t;
typedef long long int64_t;
typedef unsigned long long uint64_t;
typedef void *xpc_object_t;
typedef const void *xpc_type_t;
extern xpc_object_t xpc_copy(xpc_object_t);
extern void xpc_release(xpc_object_t);
extern xpc_object_t xpc_dictionary_create(const char *const *, const xpc_object_t *, size_t);
extern void xpc_dictionary_set_value(xpc_object_t, const char *, xpc_object_t);
extern xpc_object_t xpc_dictionary_get_value(xpc_object_t, const char *);
extern xpc_object_t xpc_array_create(const xpc_object_t *, size_t);
extern void xpc_array_append_value(xpc_object_t, xpc_object_t);
extern void xpc_array_set_value(xpc_object_t, size_t, xpc_object_t);
extern xpc_object_t xpc_array_get_value(xpc_object_t, size_t);
extern size_t xpc_array_get_count(xpc_object_t);
extern xpc_object_t xpc_bool_create(_Bool);
extern _Bool xpc_bool_get_value(xpc_object_t);
extern xpc_object_t xpc_null_create(void);
extern xpc_object_t xpc_int64_create(int64_t);
extern int64_t xpc_int64_get_value(xpc_object_t);
extern xpc_object_t xpc_string_create(const char *);
extern const char *xpc_string_get_string_ptr(xpc_object_t);
extern xpc_object_t xpc_data_create(const void *, size_t);
extern size_t xpc_data_get_length(xpc_object_t);
extern const void *xpc_data_get_bytes_ptr(xpc_object_t);
extern xpc_object_t xpc_double_create(double);
extern double xpc_double_get_value(xpc_object_t);
extern xpc_object_t xpc_date_create(int64_t);
extern int64_t xpc_date_get_value(xpc_object_t);
extern xpc_object_t xpc_uuid_create(const unsigned char *);
extern const unsigned char *xpc_uuid_get_bytes(xpc_object_t);
extern xpc_object_t xpc_fd_create(int);
extern int xpc_fd_dup(xpc_object_t);
extern int open(const char *, int, ...);
extern int close(int);
extern xpc_type_t xpc_get_type(xpc_object_t);
extern const char _xpc_error_connection_invalid;
extern int strcmp(const char *, const char *);
extern int puts(const char *);

#define CHECK(c) do { if (!(c)) { puts("xpc-copy: FAIL line " #c); return 1; } } while (0)

int main(void)
{
	xpc_object_t root = xpc_dictionary_create(0, 0, 0);
	xpc_object_t array = xpc_array_create(0, 0);
	xpc_object_t other = xpc_array_create(0, 0);
	xpc_object_t boolean = xpc_bool_create(1), null = xpc_null_create();
	xpc_object_t number = xpc_int64_create(42);
	xpc_object_t string = xpc_string_create("before");
	const char bytes[] = { 1, 0, 3 };
	xpc_object_t data = xpc_data_create(bytes, sizeof(bytes));
	CHECK(root && array && other && number && string && data);
	/* Global singletons and the same mutable value can occur in multiple slots. */
	xpc_array_append_value(array, boolean);
	xpc_array_append_value(array, null);
	xpc_array_append_value(array, number);
	xpc_array_append_value(array, number);
	xpc_array_append_value(other, number);
	xpc_dictionary_set_value(root, "array", array);
	xpc_dictionary_set_value(root, "string", string);
	xpc_dictionary_set_value(root, "data", data);
	xpc_object_t copy = xpc_copy(root);
	CHECK(copy && copy != root);
	xpc_object_t copied_array = xpc_dictionary_get_value(copy, "array");
	CHECK(copied_array && copied_array != array);
	CHECK(xpc_array_get_count(copied_array) == 4);
	CHECK(xpc_bool_get_value(xpc_array_get_value(copied_array, 0)));
	CHECK(xpc_get_type(xpc_array_get_value(copied_array, 1)) == xpc_get_type(null));
	CHECK(xpc_array_get_value(copied_array, 0) != boolean);
	CHECK(xpc_array_get_value(copied_array, 1) != null);
	CHECK(xpc_int64_get_value(xpc_array_get_value(copied_array, 2)) == 42);
	xpc_object_t replacement = xpc_int64_create(99);
	CHECK(replacement);
	xpc_array_set_value(other, 0, replacement);
	xpc_release(replacement);
	xpc_array_set_value(array, 2, boolean);
	xpc_dictionary_set_value(root, "string", number);
	CHECK(xpc_int64_get_value(xpc_array_get_value(other, 0)) == 99);
	CHECK(xpc_int64_get_value(xpc_array_get_value(copied_array, 2)) == 42);
	CHECK(strcmp(xpc_string_get_string_ptr(xpc_dictionary_get_value(copy, "string")), "before") == 0);
	xpc_object_t copied_data = xpc_dictionary_get_value(copy, "data");
	CHECK(xpc_data_get_length(copied_data) == sizeof(bytes));
	CHECK(((const char *)xpc_data_get_bytes_ptr(copied_data))[2] == 3);
	xpc_release(root);
	xpc_release(array);
	xpc_release(other);
	xpc_release(number);
	xpc_release(string);
	xpc_release(data);
	CHECK(xpc_int64_get_value(xpc_array_get_value(copied_array, 3)) == 42);
	xpc_release(copy);
	/* The last wrapper alone keeps the fileport alive, even after an
	 * intermediate wrapper and the source descriptor have been released. */
	CHECK(xpc_fd_create(-1) == 0);
	int fd = open("/dev/null", 0);
	CHECK(fd >= 0);
	xpc_object_t original_fd = xpc_fd_create(fd);
	CHECK(original_fd);
	xpc_object_t first_fd_copy = xpc_copy(original_fd);
	CHECK(first_fd_copy && first_fd_copy != original_fd);
	xpc_object_t last_fd_copy = xpc_copy(first_fd_copy);
	CHECK(last_fd_copy && last_fd_copy != first_fd_copy);
	xpc_release(original_fd);
	xpc_release(first_fd_copy);
	CHECK(close(fd) == 0);
	int duplicated_fd = xpc_fd_dup(last_fd_copy);
	CHECK(duplicated_fd >= 0);
	CHECK(close(duplicated_fd) == 0);
	xpc_release(last_fd_copy);

	/* Scalars retain their precise XPC type and payload, including empty data. */
	unsigned char uuid[16] = { 1, 2, 3, 4 };
	xpc_object_t scalars[4] = {
	    xpc_double_create(1.25), xpc_date_create(-123),
	    xpc_uuid_create(uuid), xpc_data_create("", 0)
	};
	for (size_t i = 0; i < 4; i++) {
		CHECK(scalars[i]);
		copy = xpc_copy(scalars[i]);
		CHECK(copy && copy != scalars[i] &&
		    xpc_get_type(copy) == xpc_get_type(scalars[i]));
		if (i == 0) CHECK(xpc_double_get_value(copy) == 1.25);
		if (i == 1) CHECK(xpc_date_get_value(copy) == -123);
		if (i == 2) CHECK(xpc_uuid_get_bytes(copy)[3] == 4);
		if (i == 3) CHECK(xpc_data_get_length(copy) == 0);
		xpc_release(scalars[i]);
		xpc_release(copy);
	}
	xpc_object_t error = (xpc_object_t)&_xpc_error_connection_invalid;
	copy = xpc_copy(error);
	CHECK(copy && copy != error && xpc_get_type(copy) == xpc_get_type(error));
	CHECK(xpc_dictionary_get_value(copy, "XPCErrorDescription"));
	xpc_release(copy);

	/* A cyclic container must fail and unwind rather than recurse forever. */
	root = xpc_dictionary_create(0, 0, 0);
	xpc_dictionary_set_value(root, "self", root);
	CHECK(xpc_copy(root) == 0);
	xpc_dictionary_set_value(root, "self", 0);
	xpc_release(root);
	root = xpc_int64_create(1);
	for (size_t i = 0; i < 130; i++) {
		xpc_object_t parent = xpc_array_create(0, 0);
		CHECK(parent);
		xpc_array_append_value(parent, root);
		xpc_release(root);
		root = parent;
	}
	CHECK(xpc_copy(root) == 0);
	xpc_release(root);
	puts("xpc-copy: PASS");
	return 0;
}
