// Copyright Microsoft and CHERIoT Contributors.
// SPDX-License-Identifier: MIT

/*
 * The compartment switcher, written for the CHERIoT hardware in which
 * exceptions and interrupts are separate:
 *
 *  - A synchronous exception sets MePcc, mcause and mtval and jumps to Mtcc
 *    (exception_entry_asm).  It does not change mie; mret only jumps to
 *    MePcc.
 *  - An interrupt saves the PCC in MiPcc (special register 26), clears
 *    mie and jumps to Mitcc (special register 25,
 *    interrupt_entry_asm).  MiRet (written sret: it reuses that encoding) jumps to MiPcc, sets mie and clears
 *    mip.MSIP.
 *  - mip.MSIP (bit 3) is a software interrupt request that the switcher sets.
 *
 * Design:
 *
 *  - mtdc holds the current thread's TrustedStack.  Only the interrupt handler
 *    writes it: it clears mtdc before it calls the scheduler, and then installs
 *    the thread chosen by the scheduler.  So mtdc is null exactly while the
 *    scheduler handles an interrupt, and a fault with mtdc null halts the
 *    machine: it is not the interrupted thread's fault.
 *  - The compartment call and compartment return paths run with interrupts
 *    enabled.  The call path is entered through an interrupt-enabling sentry;
 *    the return path starts by setting mie (the callee's return sentry may
 *    have disabled interrupts).  A call to an
 *    interrupt-disabled export clears mie just before jumping to the
 *    callee; the caller's setting comes back through its return sentry.
 *  - The interrupt handler is the only code that runs with interrupts
 *    disabled, the only code that saves a whole thread context, and the only
 *    caller of the scheduler.  It reaches the current thread's TrustedStack
 *    only through Miscratchc (special register 27), which holds a capability
 *    bounded to the interrupt context (TSTACK_INTERRUPT_CONTEXT_SZ).  On entry
 *    it swaps csp with Miscratchc.
 *  - The exception handler parks csp in mscratchc and branches on mcause.
 *    A yield (ecall) enables interrupts and sets MSIP, so that the interrupt
 *    handler switches threads at once; if the caller had interrupts disabled,
 *    they are disabled again when the thread resumes.  A fault enables
 *    interrupts, spills the register context onto the faulting compartment's
 *    stack (a compartment.h ErrorState) and calls the compartment's error
 *    handler.  If the handler resumes the faulting code, that code runs with
 *    interrupts enabled, even if it had disabled them.
 *  - Thread exit sets mcause to MCAUSE_THREAD_EXIT, enables interrupts and
 *    raises MSIP.
 *
 * The interfaces are those of the original switcher: the export and import
 * table formats, the TrustedStack frames, the scheduler's pick_next_thread, the
 * error handler conventions and the exported library functions.
 */

#include "export-table-assembly.h"
#include "trusted-stack-assembly.h"
#include "misc-assembly.h"
#include <errno.h>

.include "assembly-helpers.s"

#define CSR_MSHWM  0xbc1
#define CSR_MSHWMB 0xbc2

#define SCR_MITCC      25
#define SCR_MIPCC      26
#define SCR_MISCRATCHC 27

#define MIE_ENABLE  0x1
#define MIP_MSIP    0x8
#define MIP_MEIP_SHIFT 11

#define MCAUSE_ECALL       11
#define MCAUSE_INTR_MTIME  0x80000007
#define MCAUSE_INTR_MEXT   0x8000000b

#define MAX_FAULTS_PER_COMPARTMENT_CALL 1024

// A compartment.h ErrorState: the PCC and the 15 registers, as in a TrustedStack.
#define ERROR_STATE_SIZE (16 * 8)

/*
 * Permissions that a capability needs for an ErrorState to be written or read
 * through it.  Only stacks have StoreLocal.
 */
#define ERROR_STATE_PERMS 0x74 /* SL | SD | LD | MC */

/*
 * Zero [base, top).  base names a capability register by its integer name;
 * both addresses are 16-byte aligned.  base and scratch are clobbered.
 * 32 bytes per iteration, then a 16-byte tail.
 */
.macro zero_range base, top, scratch
	addi               \scratch, \top, -32
	bltu               \scratch, \base, 2f
1:
	csc                cnull, 0(c\base)
	csc                cnull, 8(c\base)
	csc                cnull, 16(c\base)
	csc                cnull, 24(c\base)
	cincoffset         c\base, c\base, 32
	bgeu               \scratch, \base, 1b
2:
	bgeu               \base, \top, 3f
	csc                cnull, 0(c\base)
	csc                cnull, 8(c\base)
3:
.endm

/*
 * Clear the two hazard pointer slots of the thread whose TrustedStack is in
 * tstack.  They exist only if there is an allocator.
 */
.macro clear_hazard_slots tstack, scratch
#ifndef CHERIOT_NO_ALLOCATOR
	clc                \scratch, TrustedStack_offset_hazardPointers(\tstack)
	csw                zero, 0(\scratch)
	csw                zero, 8(\scratch)
#endif
.endm

/*
 * Set
 *  tp: the TrustedStack,
 *  t2: the offset in it of the current TrustedStackFrame,
 *  t1: that frame.
 */
.macro find_returning_frame
	cspecialr          ctp, mtdc
	clhu               t2, TrustedStack_offset_frameoffset(ctp)
	addi               t2, t2, -TrustedStackFrame_size
	cincoffset         ct1, ctp, t2
.endm

/*
 * Pop the frame that find_returning_frame found, and restore the caller's
 * registers from it.
 */
.macro pop_returning_frame
	csh                t2, TrustedStack_offset_frameoffset(ctp)
	clc                csp, TrustedStackFrame_offset_csp(ct1)
	clc                cs0, TrustedStackFrame_offset_cs0(ct1)
	clc                cs1, TrustedStackFrame_offset_cs1(ct1)
	clc                cgp, TrustedStackFrame_offset_cgp(ct1)
	clc                cra, TrustedStackFrame_offset_cra(ct1)
.endm

/// Store / load one register at its TrustedStack (or ErrorState) offset from csp or ct1.
.macro storeCsp reg
	csc                \reg, TrustedStack_offset_\reg(csp)
.endm
.macro storeCt1 reg
	csc                \reg, TrustedStack_offset_\reg(ct1)
.endm
.macro loadCsp reg
	clc                \reg, TrustedStack_offset_\reg(csp)
.endm

	.section .text, "ax", @progbits
switcher_code_start:

	.globl compartment_switcher_sealing_key
	.p2align 3
compartment_switcher_sealing_key:
.Lsealing_key_trusted_stacks:
	.long 0
	.long 0
.Lunsealing_key_import_tables:
	.long 0
	.long 0
	.globl switcher_scheduler_entry_pcc
	.p2align 3
switcher_scheduler_entry_pcc:
	.long 0
	.long 0
	.globl switcher_scheduler_entry_cgp
	.p2align 3
switcher_scheduler_entry_cgp:
	.long 0
	.long 0
	.globl switcher_scheduler_entry_csp
	.p2align 3
switcher_scheduler_entry_csp:
	.long 0
	.long 0

/*******************************************************************************
 * Compartment call.
 *
 * Entered with interrupts enabled, through an interrupt-enabling sentry made
 * by the loader, with
 *  ra: the caller's return sentry
 *  sp, gp, s0, s1: caller state (sp checked below)
 *  t0, a0-a5: arguments
 *  t1: the callee's export table entry, sealed with the import table key
 *  tp, t2: free
 ******************************************************************************/
	.globl __Z26compartment_switcher_entryz
	.p2align 2
	.type __Z26compartment_switcher_entryz,@function
__Z26compartment_switcher_entryz:

	/*
	 * The caller's stack must be a tagged, unsealed, 16-byte aligned stack
	 * capability with exactly the compartment stack permissions, that starts
	 * where the thread's stack does.  Otherwise unwind the caller.  If a caller
	 * could raise the base, what the stack has used below it would not be
	 * zeroed, and the high-water mark for it would be lost.
	 */
	cgettag            t2, csp
	beqz               t2, .Lcommon_force_unwind
	cgettype           t2, csp
	bnez               t2, .Lcommon_force_unwind
	cgetperm           t2, csp
	li                 tp, COMPARTMENT_STACK_PERMISSIONS
	bne                tp, t2, .Lcommon_force_unwind
	cgetbase           t2, csp
	csrr               tp, CSR_MSHWMB
	bne                tp, t2, .Lcommon_force_unwind
	or                 tp, t2, sp
	andi               tp, tp, 0xf
	bnez               tp, .Lcommon_force_unwind
	// Is the stack pointer within the stack?
	bltu               sp, t2, .Lcommon_force_unwind
	cgettop            tp, csp
	bltu               tp, sp, .Lcommon_force_unwind

	// Room for another TrustedStackFrame?
	cspecialr          ct2, mtdc
	clear_hazard_slots ct2, ctp
	clhu               tp, TrustedStack_offset_frameoffset(ct2)
	cincoffset         ctp, ct2, tp
	cgettop            t2, ctp
	sub                t2, t2, tp
	addi               t2, t2, -TrustedStackFrame_size
	bltz               t2, .Lswitch_trusted_stack_exhausted

	/*
	 * Push it, with the caller's stack pointer, callee-saved registers and
	 * return address.  The callee cannot reach them there, whatever pointers
	 * the caller gives it.
	 */
	csc                csp, TrustedStackFrame_offset_csp(ctp)
	csc                cnull, TrustedStackFrame_offset_calleeExportTable(ctp)
	csh                zero, TrustedStackFrame_offset_errorHandlerCount(ctp)
	csc                cs0, TrustedStackFrame_offset_cs0(ctp)
	csc                cs1, TrustedStackFrame_offset_cs1(ctp)
	csc                cgp, TrustedStackFrame_offset_cgp(ctp)
	csc                cra, TrustedStackFrame_offset_cra(ctp)
	// ra, gp, s0, s1: free
	cspecialr          ct2, mtdc
	clhu               s1, TrustedStack_offset_frameoffset(ct2)
	addi               s1, s1, TrustedStackFrame_size
	csh                s1, TrustedStack_offset_frameoffset(ct2)
	/*
	 * From here on, refusing the call pops this frame and returns an error to
	 * the caller.  Until the callee is accepted, the stack is not written.
	 */

	// Unseal the callee's export table entry.
	LoadCapPCC         cs0, .Lunsealing_key_import_tables
	cunseal            ct1, ct1, cs0
	cgettag            s0, ct1
	beqz               s0, .Lswitch_bad_callee
	csc                ct1, TrustedStackFrame_offset_calleeExportTable(ctp)
	clhu               s0, ExportEntry_offset_functionStart(ct1)
	// s0: entry point offset; tp, t2: free

	/*
	 * The callee's stack is the caller's stack below its stack pointer: bounds
	 * [base, sp), cursor at the top rounded down to 16 bytes.
	 */
	cgetbase           tp, csp
	cgetaddr           t2, csp
	sub                t2, t2, tp
	csetaddr           csp, csp, tp
	csetboundsrounddown csp, csp, t2
	cgettop            t2, csp
	andi               t2, t2, -16
	csetaddr           csp, csp, t2
	// t2: callee stack top; tp: callee stack base

	// Is it big enough?
	clbu               s1, ExportEntry_offset_minimumStackSize(ct1)
	slli               s1, s1, 3
	addi               s1, s1, STACK_ENTRY_RESERVED_SPACE
	sub                tp, t2, tp
	bgtu               s1, tp, .Lswitch_stack_too_small

	// Zero what the stack has used below the top since it was last zeroed.
	csrr               tp, CSR_MSHWM
	csetaddr           cs1, csp, tp
	zero_range         s1, t2, gp
	cincoffset         csp, csp, -STACK_ENTRY_RESERVED_SPACE
	csrw               CSR_MSHWM, sp

	// Callee PCC and CGP from the export table.
	clbu               tp, ExportEntry_offset_flags(ct1)
	cgetbase           s1, ct1
	csetaddr           ct1, ct1, s1
	clc                cgp, ExportTable_offset_cgp(ct1)
	clc                cra, ExportTable_offset_pcc(ct1)
	cincoffset         cra, cra, s0

	/*
	 * Zero the argument registers the callee does not take: the low 3 bits of
	 * the flags are the number it takes.  Jump into a sled of 2-byte zeroing
	 * instructions, skipping one per argument.
	 */
.Lswitch_zero_arguments_load:
	auipcc             cs0, %cheriot_compartment_hi(.Lswitch_zero_arguments)
	cincoffset         cs0, cs0, %cheriot_compartment_lo_i(.Lswitch_zero_arguments_load)
	andi               t2, tp, 0x7
	slli               t2, t2, 1
	cincoffset         cs0, cs0, t2
	cjr                cs0
.Lswitch_zero_arguments:
	zeroRegisters      a0, a1, a2, a3, a4, a5, t0

	andi               t1, tp, ExportEntryInterruptStatusSwitcherMask
	zeroRegisters      tp, t2, s0, s1
	beqz               t1, .Lswitch_call
	// An interrupt-disabled callee: the rest runs with interrupts disabled.
	csrci              mie, MIE_ENABLE
.Lswitch_call:
	zeroOne            t1
	cjalr              cra

/*******************************************************************************
 * Compartment return.
 *
 * Entered through the return sentry given to a callee, to an error handler, and
 * (by the loader) to a new thread.  The top TrustedStackFrame says which is
 * returning: its count is odd exactly while an error handler runs.
 *
 * For a callee, a0, a1: return values.  Pops the frame and returns to its
 * caller.
 ******************************************************************************/
	.globl switcher_after_compartment_call
	.p2align 2
switcher_after_compartment_call:
	csrsi              mie, MIE_ENABLE
	find_returning_frame
	clhu               t0, TrustedStackFrame_offset_errorHandlerCount(ct1)
	andi               t0, t0, 1
	bnez               t0, .Lfault_handler_return
.Lswitch_pop_frame:
	clear_hazard_slots ctp, ct0
	li                 t0, TrustedStack_offset_frames
	// Returning from the thread's entry point exits the thread.
	bgeu               t0, t2, .Lthread_exit
	// Pop before touching the caller's stack, so that a fault cannot loop.
	pop_returning_frame
	// Zero the callee's part of the stack.
	csrr               tp, CSR_MSHWM
	cgetaddr           t1, csp
	csetaddr           ct2, csp, tp
	zero_range         t2, t1, tp
	csrw               CSR_MSHWM, sp
.Lswitch_return_zero:
	zeroAllRegistersExcept ra, sp, gp, s0, s1, a0, a1
	cret

/*
 * Refused calls: the callee never runs, and the caller gets an error.  The
 * stack is as the caller left it.
 */
// The callee's stack is too small.
.Lswitch_stack_too_small:
	li                 a0, -ENOTENOUGHSTACK
	j                  .Lswitch_refuse

// Not a sealed export table entry.
.Lswitch_bad_callee:
	li                 a0, -ECOMPARTMENTFAIL
.Lswitch_refuse:
	li                 a1, 0
	find_returning_frame
	pop_returning_frame
	j                  .Lswitch_return_zero

// No room for another TrustedStackFrame.  Nothing has been saved yet.
.Lswitch_trusted_stack_exhausted:
	li                 a0, -ENOTENOUGHTRUSTEDSTACK
	li                 a1, 0
	j                  .Lswitch_return_zero

// Return from the switcher itself, with a0, a1: return values.
.Lswitch_return:
	find_returning_frame
	j                  .Lswitch_pop_frame

/*
 * Unwind the current compartment invocation: return -ECOMPARTMENTFAIL to its
 * caller.  All registers are dead.
 */
.Lcommon_force_unwind:
	li                 a0, -ECOMPARTMENTFAIL
	li                 a1, 0
	j                  .Lswitch_return

/*
 * The current thread exits: tell the scheduler through the interrupt handler.
 * Interrupts are enabled, so the interrupt is taken at once.  The scheduler
 * never resumes an exited thread.
 */
.Lthread_exit:
	li                 t0, MCAUSE_THREAD_EXIT
	csrw               mcause, t0
	csrw               mtval, t0
	csrsi              mie, MIE_ENABLE
	csrsi              mip, MIP_MSIP
1:
	j                  1b

/*******************************************************************************
 * Exception entry (Mtcc).
 *
 * mie is as the faulting code had it.  All registers are live.
 ******************************************************************************/
	.globl exception_entry_asm
	.p2align 2
exception_entry_asm:
	cspecialw          mscratchc, csp
	csrr               sp, mcause
	addi               sp, sp, -MCAUSE_ECALL
	bnez               sp, .Lfault_entry
	/*
	 * Yield.  Enable interrupts (sp: the caller's mie), so that the interrupt
	 * raised by MSIP is taken at once.  The interrupt handler saves sp with
	 * the rest of the thread's context.
	 */
	csrrsi             sp, mie, MIE_ENABLE
	csrsi              mip, MIP_MSIP
	// Resumed (MiRet enabled interrupts): restore the caller's setting.
	bnez               sp, .Lecall_return
	csrci              mie, MIE_ENABLE
.Lecall_return:
	cspecialr          csp, mepcc
	cincoffset         csp, csp, 4
	cspecialw          mepcc, csp
	cspecialr          csp, mscratchc
	mret

/*
 * Start of fault handling.  If there is no current thread, the interrupt
 * handler has faulted: halt.  Otherwise enable interrupts, and park t0 and t1
 * in the TrustedStack.
 */
.Lfault_entry:
	cspecialr          csp, mtdc
	cgettag            sp, csp
	beqz               sp, .Linterrupt_halt
	csrsi              mie, MIE_ENABLE
	cspecialr          csp, mtdc
	csc                ct0, TrustedStack_offset_xpark0(csp)
	csc                ct1, TrustedStack_offset_xpark1(csp)
	/*
	 * A fault in the switcher itself (same PCC base) unwinds.  So does a jump
	 * to the switcher that is not allowed: it leaves an untagged PCC with the
	 * same base.
	 */
	cspecialr          ct0, mepcc
	cgetbase           t0, ct0
	auipcc             ct1, 0
	cgetbase           t1, ct1
	beq                t0, t1, .Lcommon_force_unwind
	// No compartment invocation left: the thread exits.
	clhu               t0, TrustedStack_offset_frameoffset(csp)
	addi               t0, t0, -(TrustedStack_offset_frames + TrustedStackFrame_size)
	bltz               t0, .Lthread_exit

/*
 * sp: TrustedStack; t0, t1 parked in it; the faulting csp in mscratchc; all
 * other registers are the faulting code's.  Interrupts are enabled.
 */
.Lfault:
	/*
	 * Unwind if an error handler was running (the count is odd), or if this
	 * invocation has faulted too often.  These checks come before anything is
	 * written to the stack.
	 */
	clhu               t0, TrustedStack_offset_frameoffset(csp)
	addi               t0, t0, -TrustedStackFrame_size
	cincoffset         ct1, csp, t0
	clhu               t1, TrustedStackFrame_offset_errorHandlerCount(ct1)
	andi               t0, t1, 1
	bnez               t0, .Lcommon_force_unwind
	addi               t1, t1, 1
	li                 t0, MAX_FAULTS_PER_COMPARTMENT_CALL
	bgtu               t1, t0, .Lcommon_force_unwind
	// Without a stackful handler, nothing is written to the stack either.
	clhu               t0, TrustedStack_offset_frameoffset(csp)
	addi               t0, t0, -TrustedStackFrame_size
	cincoffset         ct1, csp, t0
	clc                ct1, TrustedStackFrame_offset_calleeExportTable(ct1)
	cgetbase           t0, ct1
	csetaddr           ct1, ct1, t0
	clhu               t0, ExportTable_offset_errorHandler(ct1)
	addi               t0, t0, 1
	srli               t0, t0, 16
	bnez               t0, .Lfault_no_stack

	/*
	 * Can the faulting stack hold an ErrorState below its stack pointer?  It
	 * must be tagged, unsealed, have a stack's permissions, and have room.
	 */
	cspecialr          ct1, mscratchc
	cgettag            t0, ct1
	beqz               t0, .Lfault_no_stack
	cgettype           t0, ct1
	bnez               t0, .Lfault_no_stack
	cgetperm           t0, ct1
	andi               t0, t0, ERROR_STATE_PERMS
	addi               t0, t0, -ERROR_STATE_PERMS
	bnez               t0, .Lfault_no_stack
	// (Integer instructions read the address of ct1 without changing it.)
	andi               t0, t1, 7
	bnez               t0, .Lfault_no_stack
	cgettop            t0, ct1
	bltu               t0, t1, .Lfault_no_stack
	cgetbase           t0, ct1
	addi               t0, t0, ERROR_STATE_SIZE
	bltu               t1, t0, .Lfault_no_stack
	cincoffset         ct1, ct1, -ERROR_STATE_SIZE

	// Spill the faulting context there.  PCC goes in untagged.
	cspecialr          ct0, mepcc
	ccleartag          ct0, ct0
	csc                ct0, TrustedStack_offset_mepcc(ct1)
	forall storeCt1 cra, cgp, ctp, ct2, cs0, cs1, ca0, ca1, ca2, ca3, ca4, ca5
	clc                ct0, TrustedStack_offset_xpark0(csp)
	csc                ct0, TrustedStack_offset_ct0(ct1)
	clc                ct0, TrustedStack_offset_xpark1(csp)
	csc                ct0, TrustedStack_offset_ct1(ct1)
	cspecialr          ct0, mscratchc
	csc                ct0, TrustedStack_offset_csp(ct1)
	// All registers are free now.  ct1: the ErrorState.

	// The stackful error handler.
	clhu               t0, TrustedStack_offset_frameoffset(csp)
	addi               t0, t0, -TrustedStackFrame_size
	cincoffset         ctp, csp, t0
	clc                cs0, TrustedStackFrame_offset_calleeExportTable(ctp)
	cgetbase           s1, cs0
	csetaddr           cs0, cs0, s1
	clhu               s1, ExportTable_offset_errorHandler(cs0)
	// a0 = the ErrorState (also the stack), a1 = mcause, a2 = mtval.
	cmove              ca0, ct1
	csrr               a1, mcause
	csrr               a2, mtval
	cmove              csp, ct1
	j                  .Lfault_call_handler

/*
 * There is no stackful handler, or no room for its ErrorState: the faulting
 * register context is discarded.  sp: TrustedStack.
 */
.Lfault_no_stack:
	clhu               t0, TrustedStack_offset_frameoffset(csp)
	addi               t0, t0, -TrustedStackFrame_size
	cincoffset         ctp, csp, t0
	clc                cs0, TrustedStackFrame_offset_calleeExportTable(ctp)
	cgetbase           s1, cs0
	csetaddr           cs0, cs0, s1
	li                 t2, 0xffff
	clhu               s1, ExportTable_offset_errorHandlerStackless(cs0)
	beq                s1, t2, .Lcommon_force_unwind
	/*
	 * Stackless: the stack is this invocation's stack as it was given to the
	 * callee (cursor at its base).  a0 = mcause, a1 = mtval, a2 = 0.
	 */
	clc                ct0, TrustedStackFrame_offset_csp(ctp)
	cgetbase           t1, ct0
	cgetaddr           t2, ct0
	sub                t2, t2, t1
	csetaddr           ct0, ct0, t1
	csetboundsrounddown ct0, ct0, t2
	csrr               a0, mcause
	csrr               a1, mtval
	li                 a2, 0
	cmove              csp, ct0

/*
 * Call the handler at offset s1 of the compartment whose export table is in
 * s0.  tp: the current frame; sp: the handler's stack; a0-a2: its arguments.
 */
.Lfault_call_handler:
	clhu               t0, TrustedStackFrame_offset_errorHandlerCount(ctp)
	addi               t0, t0, 1
	csh                t0, TrustedStackFrame_offset_errorHandlerCount(ctp)
	clc                cra, ExportTable_offset_pcc(cs0)
	clc                cgp, ExportTable_offset_cgp(cs0)
	cgetbase           t0, cra
	csetaddr           cra, cra, t0
	cincoffset         cra, cra, s1
	zeroAllRegistersExcept ra, sp, gp, a0, a1, a2
	// Returns to switcher_after_compartment_call, as a callee does.
	j                  .Lswitch_call

/*
 * An error handler has returned, with a0: 0 to install the context at sp (an
 * ErrorState), anything else, including a tagged capability with address 0, to
 * unwind.  t1: the current frame.
 */
.Lfault_handler_return:
	cmove              ctp, ct1
	cgettag            t0, ca0
	bnez               t0, .Lcommon_force_unwind
	bnez               a0, .Lcommon_force_unwind
	// The ErrorState must be readable, and on a stack.
	cgettag            t0, csp
	beqz               t0, .Lcommon_force_unwind
	cgettype           t0, csp
	bnez               t0, .Lcommon_force_unwind
	cgetperm           t0, csp
	andi               t0, t0, ERROR_STATE_PERMS
	addi               t0, t0, -ERROR_STATE_PERMS
	bnez               t0, .Lcommon_force_unwind
	andi               t0, sp, 7
	bnez               t0, .Lcommon_force_unwind
	cgetbase           t0, csp
	bltu               sp, t0, .Lcommon_force_unwind
	cgettop            t0, csp
	addi               t0, t0, -ERROR_STATE_SIZE
	bltu               t0, sp, .Lcommon_force_unwind

	// The handler has returned: the count is even again.
	clhu               t0, TrustedStackFrame_offset_errorHandlerCount(ctp)
	addi               t0, t0, 1
	csh                t0, TrustedStackFrame_offset_errorHandlerCount(ctp)
	// The PCC is the compartment's, at the address the ErrorState gives.
	clc                ct0, TrustedStackFrame_offset_calleeExportTable(ctp)
	cgetbase           t1, ct0
	csetaddr           ct0, ct0, t1
	clc                ct0, ExportTable_offset_pcc(ct0)
	clc                ct1, TrustedStack_offset_mepcc(csp)
	cgetaddr           t1, ct1
	csetaddr           ct0, ct0, t1
	cspecialw          mepcc, ct0
	forall loadCsp cra, cgp, ctp, ct0, ct1, ct2, cs0, cs1, ca0, ca1, ca2, ca3, ca4, ca5, csp
	mret

/*******************************************************************************
 * Interrupt entry (Mitcc).
 *
 * Interrupts are disabled.  All registers are live.  Miscratchc holds the
 * current thread's TrustedStack, bounded to the interrupt context.
 ******************************************************************************/
	.globl interrupt_entry_asm
	.p2align 2
interrupt_entry_asm:
	cspecialrw         csp, SCR_MISCRATCHC, csp
	forall storeCsp cra, cgp, ctp, ct0, ct1, ct2, cs0, cs1, ca0, ca1, ca2, ca3, ca4, ca5
	cspecialr          cra, SCR_MISCRATCHC
	csc                cra, TrustedStack_offset_csp(csp)
	cspecialr          cra, SCR_MIPCC
	csc                cra, TrustedStack_offset_mepcc(csp)
	cspecialr          cra, mepcc
	csc                cra, TrustedStack_offset_excPcc(csp)
	cspecialr          cra, mscratchc
	csc                cra, TrustedStack_offset_mscratchc(csp)
	csrr               t0, mcause
	csw                t0, TrustedStack_offset_mcause(csp)
	csrr               t1, mtval
	csw                t1, TrustedStack_offset_mtval(csp)
#ifdef CONFIG_MSHWM
	csrr               t2, CSR_MSHWM
	csw                t2, TrustedStack_offset_mshwm(csp)
	csrr               t2, CSR_MSHWMB
	csw                t2, TrustedStack_offset_mshwmb(csp)
#endif
	/*
	 * mie is not saved: an interrupted thread had interrupts enabled, and the
	 * loader starts every thread with interrupts enabled.
	 */

	/*
	 * The cause for the scheduler: a software interrupt (yield or thread
	 * exit, which leave their cause in mcause), else external, else timer.
	 */
	csrr               t2, mip
	andi               a1, t2, MIP_MSIP
	beqz               a1, 1f
	mv                 a1, t0
	j                  2f
1:
	srli               t2, t2, MIP_MEIP_SHIFT
	andi               t2, t2, 1
	li                 a1, MCAUSE_INTR_MTIME
	beqz               t2, 2f
	li                 a1, MCAUSE_INTR_MEXT
2:
	/*
	 * TrustedStack *pick_next_thread(TrustedStack *sealedTStack, size_t mcause,
	 *                                size_t mepc, size_t mtval)
	 */
	// No current thread until the scheduler returns one (see .Lfault_entry).
	li                 a0, 0
	cspecialrw         ca0, mtdc, ca0
	LoadCapPCC         cs0, .Lsealing_key_trusted_stacks
	cseal              ca0, ca0, cs0
	clc                ca2, TrustedStack_offset_mepcc(csp)
	cgetaddr           a2, ca2
	mv                 a3, t1
	LoadCapPCC         csp, switcher_scheduler_entry_csp
	LoadCapPCC         cgp, switcher_scheduler_entry_cgp
	LoadCapPCC         cra, switcher_scheduler_entry_pcc
	zeroAllRegistersExcept ra, sp, gp, a0, a1, a2, a3
	cjalr              cra

	// a0: the thread to run, sealed.  Interrupts are disabled.
	LoadCapPCC         ct0, .Lsealing_key_trusted_stacks
	cunseal            ct0, ca0, ct0
	cgettag            t1, ct0
	beqz               t1, .Linterrupt_halt
	// Install the thread.
	cspecialw          mtdc, ct0
	li                 t1, TSTACK_INTERRUPT_CONTEXT_SZ
	csetboundsexact    csp, ct0, t1

	// sp: the thread's interrupt context.
#ifdef CONFIG_MSHWM
	clw                t0, TrustedStack_offset_mshwm(csp)
	csrw               CSR_MSHWM, t0
	clw                t0, TrustedStack_offset_mshwmb(csp)
	csrw               CSR_MSHWMB, t0
#endif
	clw                t0, TrustedStack_offset_mcause(csp)
	csrw               mcause, t0
	clw                t0, TrustedStack_offset_mtval(csp)
	csrw               mtval, t0
	clc                ct0, TrustedStack_offset_excPcc(csp)
	cspecialw          mepcc, ct0
	clc                ct0, TrustedStack_offset_mscratchc(csp)
	cspecialw          mscratchc, ct0
	cspecialw          SCR_MISCRATCHC, csp
	clc                ct0, TrustedStack_offset_mepcc(csp)
	cspecialw          SCR_MIPCC, ct0
	forall loadCsp cra, cgp, ctp, ct0, ct1, ct2, cs0, cs1, ca0, ca1, ca2, ca3, ca4, ca5, csp
	sret                                    // MiRet

/*
 * The scheduler faulted while handling an interrupt, or returned something that
 * is not a thread.  Halt, with interrupts disabled.
 */
.Linterrupt_halt:
	csrci              mie, MIE_ENABLE
1:
	j                  1b

/*******************************************************************************
 * Switcher-exported library functions.
 *
 * They run with interrupts enabled.  They touch only the argument registers and
 * do not use the stack.  A fault here (same PCC base as the switcher) unwinds
 * the caller.
 ******************************************************************************/

// Whether the trusted stack has room for a0 more frames.
	.p2align 2
	.type __Z23trusted_stack_has_spacei,@function
__Z23trusted_stack_has_spacei:
	// No if the multiplication below would overflow.
	li                 a1, 0xffffffff / TrustedStackFrame_size
	bgtu               a0, a1, 1f
	li                 a2, TrustedStackFrame_size
	mul                a2, a0, a2
	cspecialr          ca0, mtdc
	clhu               a1, TrustedStack_offset_frameoffset(ca0)
	cgetlen            a0, ca0
	sub                a0, a0, a1
	// Yes unless the space left is less than the space needed.
	sltu               a0, a0, a2
	xori               a0, a0, 1
	j                  2f
1:
	li                 a0, 0
2:
	li                 a1, 0
	li                 a2, 0
	cret

// The stack given to the current compartment invocation (cursor at its base).
	.p2align 2
	.type __Z22switcher_recover_stackv,@function
__Z22switcher_recover_stackv:
	cspecialr          ca0, mtdc
	clhu               a1, TrustedStack_offset_frameoffset(ca0)
	addi               a1, a1, -TrustedStackFrame_size
	cincoffset         ca0, ca0, a1
	clc                ca0, TrustedStackFrame_offset_csp(ca0)
	cgetbase           a2, ca0
	cgetaddr           a1, ca0
	sub                a1, a1, a2
	csetaddr           ca0, ca0, a2
	csetboundsrounddown ca0, ca0, a1
	li                 a1, 0
	li                 a2, 0
	cret

#ifndef CHERIOT_NO_ALLOCATOR
// A store-only capability to this thread's hazard pointer slots.
	.p2align 2
	.type __Z28switcher_thread_hazard_slotsv,@function
__Z28switcher_thread_hazard_slotsv:
	cspecialr          ca0, mtdc
	clc                ca0, TrustedStack_offset_hazardPointers(ca0)
	cret
#endif

// The current thread's ID (0 if there is no thread).
	.p2align 2
	.type __Z13thread_id_getv,@function
__Z13thread_id_getv:
	cspecialr          ca0, mtdc
	cgettag            a1, ca0
	beqz               a1, 0f
	clh                a0, TrustedStack_offset_threadID(ca0)
0:
	li                 a1, 0
	cret

#ifndef CHERIOT_NO_ALLOCATOR
// The stack high-water mark.
	.p2align 2
	.type __Z25stack_lowest_used_addressv,@function
__Z25stack_lowest_used_addressv:
	csrr               a0, CSR_MSHWM
	cret
#endif

/*
 * Mark this invocation's error handler, if one is running, as finished: clear
 * the low bit of its errorHandlerCount.
 */
	.p2align 2
	.type __Z25switcher_handler_finishedv,@function
__Z25switcher_handler_finishedv:
	cspecialr          ca1, mtdc
	clhu               a0, TrustedStack_offset_frameoffset(ca1)
	addi               a0, a0, -TrustedStackFrame_size
	cincoffset         ca1, ca1, a0
	clhu               a0, TrustedStackFrame_offset_errorHandlerCount(ca1)
	andi               a0, a0, -2
	csh                a0, TrustedStackFrame_offset_errorHandlerCount(ca1)
	li                 a0, 0
	li                 a1, 0
	cret

/*
 * Reset this invocation's count of handled faults to 0, and return the old
 * count.  The low bit of errorHandlerCount, whether a handler is running, does
 * not change.
 */
	.p2align 2
	.type __Z39switcher_handler_invocation_count_resetv,@function
__Z39switcher_handler_invocation_count_resetv:
	cspecialr          ca1, mtdc
	clhu               a0, TrustedStack_offset_frameoffset(ca1)
	addi               a0, a0, -TrustedStackFrame_size
	cincoffset         ca1, ca1, a0
	clhu               a0, TrustedStackFrame_offset_errorHandlerCount(ca1)
	andi               a2, a0, 1
	csh                a2, TrustedStackFrame_offset_errorHandlerCount(ca1)
	srli               a0, a0, 1
	li                 a1, 0
	li                 a2, 0
	cret

/*
 * The export table: space for the PCC, CGP and the two error handler offsets
 * (unused), then one entry per exported function.
 */
	.section .compartment_export_table,"a",@progbits
	.p2align 3
	.space 20, 0

.macro export function, prefix=__library_export_libcalls
	.type	\prefix\function,@object
	.globl	\prefix\function
	.p2align	2
\prefix\function:
	.half	\function-switcher_code_start
	// Number of argument registers (ignored for library exports)
	.byte	0
	// Interrupts enabled
	.byte	8
	.size	\prefix\function, 4
.endm

// The switcher entry point must be first; see loader/boot.cc.
export __Z26compartment_switcher_entryz, __export_switcher
export __Z23trusted_stack_has_spacei
export __Z22switcher_recover_stackv
#ifndef CHERIOT_NO_ALLOCATOR
export __Z28switcher_thread_hazard_slotsv
#endif
export __Z13thread_id_getv
#ifndef CHERIOT_NO_ALLOCATOR
export __Z25stack_lowest_used_addressv
#endif
export __Z25switcher_handler_finishedv
export __Z39switcher_handler_invocation_count_resetv
