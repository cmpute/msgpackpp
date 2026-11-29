/* For the translator only, ahead of the `assert.h` of the system.
   The one of glibc casts through a macro of its own that Zig cannot
   translate, and every cast macro of CPython uses `assert`. With NDEBUG,
   which a CPython of the distributor is built with, it does nothing, and
   neither does this. */
static inline void __zig_assert_noop(void) {}
#undef assert
#undef assert_perror
#define assert(expr) (__zig_assert_noop())
#define assert_perror(errnum) (__zig_assert_noop())
