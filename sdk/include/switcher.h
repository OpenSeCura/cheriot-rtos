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
 * Marks the error handler of this compartment invocation, if one is running, as
 * finished.
 *
 * The switcher uses this mark to tell a return from an error handler from a
 * return from the compartment call, and a fault in an error handler from a
 * fault elsewhere.  An error handler that returns to the switcher does not need
 * this.  One that jumps out instead must call it first: otherwise, the eventual
 * return from the compartment call is treated as the error handler's.
 * Conversely, an error handler that calls this must not then return to the
 * switcher: that would return from the compartment call, with the handler's
 * result as the call's return value.
 *
 * This does not change the count of handled faults: only a fault whose error
 * handler returns to the switcher counts towards the limit.  See
 * `switcher_handler_invocation_count_reset`.
 */
__cheri_libcall void switcher_handler_finished(void);

/**
 * Resets the switcher's count of invocations.
 *
 * The switcher places a limit on the number of times a compartment invocation
 * may fault (default 512).  This prevents a compartment from getting stuck
 * partially recovering from errors.  This function resets the count to zero.
 * It should be called from outer compartments' run loops and from places where
 * the caller is certain that error handling is making forward progress.
 *
 * This does not mark a running error handler as finished, see
 * `switcher_handler_finished`.
 *
 * Returns the previous count: the number of faults whose error handler has
 * returned to the switcher.
 */
__cheri_libcall uint16_t switcher_handler_invocation_count_reset(void);
