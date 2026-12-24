#pragma once
// Keep Windows 10's inline lookaside operations. The sample's unrelated
// topology tables also reference newer KS metadata from the 26100 headers.
#include <ntddk.h>
#include <wdmguid.h>
#undef NTDDI_VERSION
#define NTDDI_VERSION NTDDI_WIN11_GE
