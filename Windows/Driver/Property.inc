
#pragma code_seg("PAGE")
NTSTATUS ShenglinProperty(PPCPROPERTY_REQUEST request)
{
    PAGED_CODE();
    // PortCls supplies a buffered value. Only the LocalSystem service may feed it.
    if (KeGetCurrentIrql() != PASSIVE_LEVEL ||
        !SeSinglePrivilegeCheck(RtlConvertLongToLuid(SE_TCB_PRIVILEGE), UserMode))
        return STATUS_ACCESS_DENIED;
    if (!request->MajorTarget || !request->Value) return STATUS_INVALID_PARAMETER;
    auto wave = reinterpret_cast<CMiniportWaveRT*>(request->MajorTarget);
    ULONG generation;
    if (request->Verb == KSPROPERTY_TYPE_GET && request->ValueSize == sizeof(generation)) {
        generation = wave->input.demand();
        RtlCopyMemory(request->Value, &generation, sizeof(generation));
        return STATUS_SUCCESS;
    }
    if (request->Verb != KSPROPERTY_TYPE_SET || request->ValueSize != 1924)
        return STATUS_INVALID_PARAMETER;
    RtlCopyMemory(&generation, request->Value, sizeof(generation));
    return wave->input.push(generation, static_cast<UCHAR*>(request->Value) + 4)
        ? STATUS_SUCCESS : STATUS_DEVICE_NOT_READY;
}
