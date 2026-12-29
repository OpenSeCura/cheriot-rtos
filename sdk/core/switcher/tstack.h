// Copyright Microsoft and CHERIoT Contributors.
// SPDX-License-Identifier: MIT

#pragma once

#include <cdefs.h>
#include <cheri.hh>
#include <stddef.h>
#include <stdint.h>

struct TrustedStackFrame
{
	/**
	 * Caller's stack pointer, at time of cross-compartment entry.
	 *
	 * The address of this pointer is the (upper) limit of the stack capability
	 * given to the callee.
	 */
	void *csp;
	/**
	 * The callee's export table.  This is stored here so that we can find the
	 * compartment's error handler, if we need to invoke the error handler
	 * during this call.
	 */
	void *calleeExportTable;
	/**
	 * Value indicating the number of times that this compartment invocation
	 * has faulted.  This is incremented whenever we hit a fault in the
	 * compartment and then again once it returns.  This means that the low bit
	 * indicates whether we're currently processing a fault.  A double fault
	 * will forcibly unwind the stack.
	 */
	uint16_t errorHandlerCount;
	/**
	 * The caller's callee-saved registers, globals pointer and return address.
	 * They are here, not on the caller's stack, so that the callee cannot reach
	 * them even if the caller gives it a pointer to that stack.
	 */
	void *cs0;
	void *cs1;
	void *cgp;
	void *cra;
};

/**
 * Each thread in the system has, and is identified by, its Trusted Stack.
 * These structures hold an activation frame (a TrustedStackFrame) for each
 * active cross-compartment call, the register context saved by the interrupt
 * handler (everything before `frameoffset`), and two slots in which the
 * exception handler parks registers.
 */
template<size_t NFrames>
struct TrustedStackGeneric
{
	/// The PCC at which the thread resumes.
	void  *mepcc;
	void  *cra; // c1
	void  *csp; // c2
	void  *cgp; // c3
	void  *ctp; // c4
	void  *ct0; // c5
	void  *ct1; // c6
	void  *ct2; // c7
	void  *cs0; // c8
	void  *cs1; // c9
	void  *ca0; // c10
	void  *ca1; // c11
	void  *ca2; // c12
	void  *ca3; // c13
	void  *ca4; // c14
	void  *ca5; // c15
	/// The thread's mtval.
	uint32_t mtval;
	size_t   mcause;
#ifdef CONFIG_MSHWM
	uint32_t mshwm;
	uint32_t mshwmb;
#endif
	/// The thread's MePcc (the PCC of its last synchronous exception).
	void *excPcc;
	/// The thread's mscratchc.
	void *mscratchc;
	/**
	 * Offset of the first unused frame.  This and the thread ID are not part of
	 * the interrupt context, so they do not share a capability-sized word with
	 * anything that is.
	 */
	uint16_t frameoffset;
	/**
	 * The ID of the current thread.  Never modified during execution.
	 */
	uint16_t threadID;
	/// This thread's hazard pointer slots.  Null if there is no allocator.
	void *hazardPointers;
	/// Exception handler parking slots (not part of the interrupt context).
	void *xpark0;
	void *xpark1;
	/**
	 * The trusted stack.  There is always one frame, describing the entry
	 * point.  If this is popped then we have run off the stack and the thread
	 * will exit.
	 */
	TrustedStackFrame frames[NFrames + 1];
};
using TrustedStack = TrustedStackGeneric<0>;

#define STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(field, regname)            \
	static_assert(offsetof(TrustedStack, field) ==                             \
	              sizeof(void *) *                                             \
	                static_cast<size_t>(CHERI::RegisterNumber::regname))

STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(cra, CRA); //  1
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(csp, CSP); //  2
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(cgp, CGP); //  3
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(ctp, CTP); //  4
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(ct0, CT0); //  5
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(ct1, CT1); //  6
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(ct2, CT2); //  7
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(cs0, CS0); //  8
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(cs1, CS1); //  9
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(ca0, CA0); // 10
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(ca1, CA1); // 11
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(ca2, CA2); // 12
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(ca3, CA3); // 13
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(ca4, CA4); // 14
STATIC_ASSERT_TRUSTED_STACK_REGISTER_OFFSET(ca5, CA5); // 15

#include "trusted-stack-assembly.h"
