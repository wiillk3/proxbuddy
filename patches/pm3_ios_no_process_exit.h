//-----------------------------------------------------------------------------
// Force-included when building libpm3client and the iOS helper tools.
// Rewrites libc exit() so the in-process client cannot terminate ProxBuddy.
//-----------------------------------------------------------------------------
#ifndef PM3_IOS_NO_PROCESS_EXIT_H
#define PM3_IOS_NO_PROCESS_EXIT_H

#ifndef PM3_IOS_EXIT_IMPLEMENTATION

#ifdef __cplusplus
extern "C" {
#endif
// noreturn, like libc exit(): pm3_ios_exit longjmps, ends the thread, or aborts.
__attribute__((noreturn)) void pm3_ios_exit(int status);
#ifdef __cplusplus
}
#endif

#ifdef exit
#undef exit
#endif
#define exit(status) pm3_ios_exit(status)

#endif /* PM3_IOS_EXIT_IMPLEMENTATION */

#endif
