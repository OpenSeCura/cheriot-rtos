#pragma once
#include <cdefs.h>
#include <stddef.h>
#include <stdint.h>

/**
 * \file
 *
 * APIs for interacting with the switcher.
 */

/**
 * Returns true if the trusted stack contains at least `requiredFrames` frames
 * past the current one, false otherwise.
 *
 * Note: This is faster than calling either `trusted_stack_index` or
 * `trusted_stack_size` and so should be preferred in guards.
 */
__cheri_libcall _Bool trusted_stack_has_space(int requiredFrames);

/**
 * Recover the stack value that was passed into a compartment on
 * cross-compartment call.  This allows sub-compartment compartmentalization
 * (e.g. running another OS in a compartment) where the monitor in the
 * compartment uses heap-allocated stacks for the nested compartments, while
 * providing a mechanism for the monitor to recover the stack.
 */
__cheri_libcall void *switcher_recover_stack(void);

#ifndef CHERIOT_NO_ALLOCATOR
/**
 * Returns a store-only capability to two hazard pointer slots for the current
 * thread.  Objects stored here will not be deallocated until (at least) the
 * next cross-compartment call or until they are explicitly overwritten.
 */
__cheri_libcall void **switcher_thread_hazard_slots(void);
#endif

#ifndef CHERIOT_NO_ALLOCATOR
/**
 * Returns the lowest address that has been stored to on the stack in this
 * compartment invocation.
 */
__cheri_libcall ptraddr_t stack_lowest_used_address(void);
#endif

/**
 * Resets the switcher's count of invocations.
 *
 * Switcher place a limit on the number of times a compartment invocation may
 * fault (default 512).  This prevents a compartment from getting stuck
 * partially recovering from errors.  This function resets the count to zero.
 * It should be called from outer compartments' run loops and from places where
 * the caller is certain that error handling is making forward progress.
 *
 * Note: This also marks the error handler, if one is running, as finished.  The
 * switcher uses that mark to tell a return from an error handler from a return
 * from the compartment call.  An error handler that jumps out, rather than
 * returning to the switcher, must therefore call this first: otherwise, the
 * eventual return from the compartment call is treated as the error handler's.
 * Conversely, an error handler that calls this must not then return to the
 * switcher: that would return from the compartment call, with the handler's
 * result as the call's return value.
 *
 * Returns the previous value of the invocation count.  The low bit is set if
 * an error handler is currently running, the remaining bits are the count.
 */
__cheri_libcall uint16_t switcher_handler_invocation_count_reset(void);
