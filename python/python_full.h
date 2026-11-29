/* The whole API of CPython, for a build that goes with one version of it:
   the macros read the objects directly, where the limited API makes calls.
   The header is the one of the interpreter that the build is for; the
   module refuses to load into another version. */
#include <Python.h>
