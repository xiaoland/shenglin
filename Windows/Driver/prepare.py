"""Stage a capture-only build of the pinned Microsoft SYSVAD sample."""
from pathlib import Path
import shutil
import subprocess
import sys

revision = "bc620750290b6bd463a8168ade5e54255ab9cac7"
root = Path(sys.argv[1]).resolve()
out = Path(sys.argv[2]).resolve()
if subprocess.check_output(["git", "-C", root, "rev-parse", "HEAD"], text=True).strip() != revision:
    raise SystemExit("Unexpected Windows-driver-samples revision")
src = root / "audio/sysvad"
for sub in ("", "EndpointsCommon", "TabletAudioSample"):
    (out / sub).mkdir(parents=True, exist_ok=True)
    for path in (src / sub).iterdir():
        if path.suffix.lower() in (".cpp", ".h"):
            shutil.copy(path, out / sub)
shutil.copy(root / "LICENSE", out)

def replace(file, start, end, value):
    path = out / file
    text = path.read_text(encoding="utf-8")
    i = text.index(start)
    j = text.index(end, i + len(start)) if end else i + len(start)
    path.write_text(text[:i] + value + text[j:], encoding="utf-8")

replace("adapter.cpp", "    // Install wave+topology filters for render", "    // Install wave+topology filters for capture", "")
replace("TabletAudioSample/minipairs.h", "    &MicArray1Miniports,", "};", "")
table = "TabletAudioSample/micinwavtable.h"
replace(table, "    { // 0", "    { // 7", "")
replace(table, "    { // 7", None, "    { // 0")
replace(table, "8000    // Min Sample Rate", None, "48000   // Min Sample Rate")
replace(table, "MICIN_MAX_INPUT_STREAMS             5", None, "MICIN_MAX_INPUT_STREAMS             1")
replace(table, "    {\n        STATIC_AUDIO_SIGNALPROCESSINGMODE_SPEECH", "};", "")
replace(table, "static\nPCPROPERTY_ITEM PropertiesMicInWaveFilter[] =\n{", None, """
NTSTATUS ShenglinProperty(PPCPROPERTY_REQUEST request);
static const GUID ShenglinSet = {0x9bb3bf67,0x6f17,0x42fd,{0x8b,0x25,0x3c,0x16,0x36,0x43,0x7d,0x92}};
static PCPROPERTY_ITEM PropertiesMicInWaveFilter[] = {
    { &ShenglinSet, 1, KSPROPERTY_TYPE_GET | KSPROPERTY_TYPE_SET, ShenglinProperty },""")
wave = "EndpointsCommon/minwavert.h"
replace(wave, "class CMiniportWaveRT : ", None, '#include "Injection.h"\nclass CMiniportWaveRT : ')
replace(wave, "private:\n    ULONG                               m_ulLoopbackAllocated", None,
        "public:\n    Injection input;\nprivate:\n    ULONG                               m_ulLoopbackAllocated")
stream = "EndpointsCommon/minwavertstream.cpp"
replace(stream, "    if (m_bCapture)\n    {\n        ReadRegistrySettings();", "    else if (!g_DoNotCreateDataFiles)", "")
replace(stream, "    else if (!g_DoNotCreateDataFiles)", None, "    if (!m_bCapture && !g_DoNotCreateDataFiles)")
replace(stream, "    m_KsState = State_;", None,
        "    m_pMiniport->input.state(this, State_ == KSSTATE_RUN);\n    m_KsState = State_;")
replace(stream, "    if (NULL != m_pMiniport)\n    {", None,
        "    if (NULL != m_pMiniport)\n    {\n        m_pMiniport->input.state(this, false);")
replace(stream, "m_ToneGenerator.GenerateSine(", None, "m_pMiniport->input.read(")
here = Path(__file__).parent
shutil.copy(here / "Injection.h", out)
with (out / "EndpointsCommon/minwavert.cpp").open("a") as f:
    f.write((here / "Property.inc").read_text())
replace("EndpointsCommon/minwavert.cpp", "#include <sysvad.h>", None, "#include <ntddk.h>\n#include <sysvad.h>")
replace("adapter.cpp", "DWORD g_DisableUsbSideband = 0;", None, "DWORD g_DisableUsbSideband = 1;")
pairs = "TabletAudioSample/minipairs.h"
replace(pairs, "// Describe buffer size constraints", "// Capture miniports.", "")
replace(pairs, "NULL, 0, NULL,                          // audio module settings.\n};", "PENDPOINT_MINIPAIR  g_CaptureEndpoints", "NULL, 0, NULL,\n};\n#define g_cRenderEndpoints 0\nstatic\n")
replace("adapter.cpp", "NTSTATUS \nInstallAllRenderFilters(", "NTSTATUS \nInstallEndpointCaptureFilters(", "")
shutil.copy(here / "Target.h", out)
