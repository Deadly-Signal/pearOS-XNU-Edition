#ifndef __OS_INTERNAL_ATOMIC_H
#define __OS_INTERNAL_ATOMIC_H

/*
 * Compatibility shim for xnu-12377.
 *
 * libdispatch's kernel firehose code includes <internal/atomic.h> (commented
 * "os/internal/atomic.h"), a KDK-private kernel header. It provides the
 * os_atomic_* API plus the field-access ("2o") wrappers. XNU's own
 * <os/atomic.h> and <os/atomic_private.h> provide the base API, so forward to
 * them and define the wrappers libdispatch uses.
 *
 * SPDX-License-Identifier: MIT
 */

#include <os/atomic.h>
#include <os/atomic_private.h>

#ifndef os_atomic_load2o
#define os_atomic_load2o(p, f, m)         os_atomic_load(&(p)->f, m)
#define os_atomic_load_with_dependency_on2o(p, f, e) \
	os_atomic_load_with_dependency_on(&(p)->f, e)
#define os_atomic_store2o(p, f, v, m)     os_atomic_store(&(p)->f, (v), m)
#define os_atomic_xchg2o(p, f, v, m)      os_atomic_xchg(&(p)->f, (v), m)
#define os_atomic_cmpxchg2o(p, f, e, v, m) \
	os_atomic_cmpxchg(&(p)->f, e, v, m)
#define os_atomic_cmpxchgv2o(p, f, e, v, g, m) \
	os_atomic_cmpxchgv(&(p)->f, e, v, g, m)
#define os_atomic_cmpxchgvw2o(p, f, e, v, g, m) \
	os_atomic_cmpxchgvw(&(p)->f, e, v, g, m)
#define os_atomic_add2o(p, f, v, m)       os_atomic_add(&(p)->f, (v), m)
#define os_atomic_add_orig2o(p, f, v, m)  os_atomic_add_orig(&(p)->f, (v), m)
#define os_atomic_sub2o(p, f, v, m)       os_atomic_sub(&(p)->f, (v), m)
#define os_atomic_sub_orig2o(p, f, v, m)  os_atomic_sub_orig(&(p)->f, (v), m)
#define os_atomic_and2o(p, f, v, m)       os_atomic_and(&(p)->f, (v), m)
#define os_atomic_and_orig2o(p, f, v, m)  os_atomic_and_orig(&(p)->f, (v), m)
#define os_atomic_or2o(p, f, v, m)        os_atomic_or(&(p)->f, (v), m)
#define os_atomic_or_orig2o(p, f, v, m)   os_atomic_or_orig(&(p)->f, (v), m)
#define os_atomic_xor2o(p, f, v, m)       os_atomic_xor(&(p)->f, (v), m)
#define os_atomic_xor_orig2o(p, f, v, m)  os_atomic_xor_orig(&(p)->f, (v), m)
#define os_atomic_inc2o(p, f, m)          os_atomic_inc(&(p)->f, m)
#define os_atomic_inc_orig2o(p, f, m)     os_atomic_inc_orig(&(p)->f, m)
#define os_atomic_dec2o(p, f, m)          os_atomic_dec(&(p)->f, m)
#define os_atomic_dec_orig2o(p, f, m)     os_atomic_dec_orig(&(p)->f, m)
#define os_atomic_rmw_loop2o(p, f, ov, nv, m, ...) \
	os_atomic_rmw_loop(&(p)->f, ov, nv, m, __VA_ARGS__)
#endif

/*
 * XNU's <os/atomic_private.h> has os_atomic_cmpxchgv() but not the weak
 * cmpxchgvw() alias that libdispatch calls directly. The strong form is safe
 * here: the callers are inside rmw-loop retry paths.
 */
#ifndef os_atomic_cmpxchgvw
#define os_atomic_cmpxchgvw(p, e, v, g, m) os_atomic_cmpxchgv(p, e, v, g, m)
#endif

#endif /* __OS_INTERNAL_ATOMIC_H */
