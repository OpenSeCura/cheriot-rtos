// Copyright Microsoft and CHERIoT Contributors.
// SPDX-License-Identifier: MIT

#pragma once
#include <assembly-helpers.h>
EXPORT_ASSEMBLY_OFFSET(TrustedStack, mepcc, 0 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, cra, 1 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, csp, 2 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, cgp, 3 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, ctp, 4 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, ct0, 5 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, ct1, 6 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, ct2, 7 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, cs0, 8 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, cs1, 9 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, ca0, 10 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, ca1, 11 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, ca2, 12 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, ca3, 13 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, ca4, 14 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, ca5, 15 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, mtval, 16 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, mcause, (16 * 8) + 4)
#ifdef CONFIG_MSHWM
EXPORT_ASSEMBLY_OFFSET(TrustedStack, mshwm, 17 * 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, mshwmb, (17 * 8) + 4)

// Size of everything up to this point
#	define TSTACK_REGFRAME_SZ (18 * 8)
#else
// Size of everything up to this point
#	define TSTACK_REGFRAME_SZ ((16 * 8) + (2 * 4))
#endif
/*
 * The saved MePcc and mscratchc, then frameoffset and threadID (padded to 8
 * bytes), then the hazard pointer slots and the two exception parking slots.
 */
#define TSTACK_HEADER_SZ 48
// The basic trusted stack is the size of the save area, the header, and then
// a single trusted stack frame used for the unwind state of the initial
// thread. (8 * 7) is the size of TrustedStackFrame and will match the value
// below.
EXPORT_ASSEMBLY_SIZE(TrustedStack,
                     TSTACK_REGFRAME_SZ + TSTACK_HEADER_SZ + (8 * 7))
EXPORT_ASSEMBLY_OFFSET(TrustedStack,
                       frames,
                       TSTACK_REGFRAME_SZ + TSTACK_HEADER_SZ)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, excPcc, TSTACK_REGFRAME_SZ)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, mscratchc, TSTACK_REGFRAME_SZ + 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, frameoffset, TSTACK_REGFRAME_SZ + 16)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, threadID, TSTACK_REGFRAME_SZ + 18)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, hazardPointers, TSTACK_REGFRAME_SZ + 24)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, xpark0, TSTACK_REGFRAME_SZ + 32)
EXPORT_ASSEMBLY_OFFSET(TrustedStack, xpark1, TSTACK_REGFRAME_SZ + 40)

/*
 * The interrupt handler reaches the current thread's TrustedStack only
 * through a capability bounded to this prefix (it ends before frameoffset, the
 * exception parking slots and the frames).
 */
#define TSTACK_INTERRUPT_CONTEXT_SZ TrustedStack_offset_frameoffset

EXPORT_ASSEMBLY_OFFSET(TrustedStackFrame, csp, 0)
EXPORT_ASSEMBLY_OFFSET(TrustedStackFrame, calleeExportTable, 8)
EXPORT_ASSEMBLY_OFFSET(TrustedStackFrame, errorHandlerCount, 16)
EXPORT_ASSEMBLY_OFFSET(TrustedStackFrame, cs0, 24)
EXPORT_ASSEMBLY_OFFSET(TrustedStackFrame, cs1, 32)
EXPORT_ASSEMBLY_OFFSET(TrustedStackFrame, cgp, 40)
EXPORT_ASSEMBLY_OFFSET(TrustedStackFrame, cra, 48)
EXPORT_ASSEMBLY_SIZE(TrustedStackFrame, (8 * 7))

#define TSTACKOFFSET_FIRSTFRAME TrustedStack_offset_frames
