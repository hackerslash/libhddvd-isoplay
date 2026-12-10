/*
 * The C++ code linked in (libc++, RtAudio) registers its static destructors with __cxa_atexit for this
 * library (&__dso_handle). A shared library normally runs them at dlclose through __cxa_finalize, called from
 * crtbeginS.o, which Zig does not link: they would stay registered, and exit() would call them after the
 * library was unloaded (a crash at the host's exit).
 */
#if defined(__linux__)
extern void *__dso_handle;
extern void __cxa_finalize(void *dso);

__attribute__((destructor)) static void RunStaticDestructors(void)
{
    __cxa_finalize(&__dso_handle);
}
#endif
