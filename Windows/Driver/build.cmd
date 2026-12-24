@echo off
setlocal
rem Run in the prepared source tree with an x64 VS developer environment.
set "kit=10.0.26100.0"
set "km=%~1\Include\%kit%\km"
set "lib=%~1\Lib\%kit%\km\x64;%~1\Lib\wdf\kmdf\x64\1.31;%lib%"
set "include=%km%;%km%\crt;%~1\Include\wdf\kmdf\1.31;%include%"
if not exist package mkdir package
cl /nologo /c /MP4 /kernel /O2 /GS /Zp8 /Zl /Gy /GR- /Gz /W3 /guard:cf /std:c++17 /I. /IEndpointsCommon /ITabletAudioSample /D_AMD64_ /DAMD64 /D_WIN64 /FITarget.h /D_WIN32_WINNT=0x0A00 /DNTDDI_VERSION=0x0A000008 /DUNICODE /D_UNICODE /DPC_IMPLEMENTATION /DSYSVAD_USB_SIDEBAND /D_USE_WAVERT_ /D_NEW_DELETE_OPERATORS_ /DDEBUG_LEVEL=DEBUGLVL_TERSE /DKMDF_VERSION_MAJOR=1 /DKMDF_VERSION_MINOR=31 UsbHsDevice.cpp adapter.cpp basetopo.cpp common.cpp hw.cpp kshelper.cpp savedata.cpp ToneGenerator.cpp TabletAudioSample\*.cpp EndpointsCommon\*.cpp || exit /b 1
link /nologo /driver /kernel /nodefaultlib /subsystem:native /entry:FxDriverEntry /opt:ref /guard:cf /out:package\ShenglinMic.sys *.obj portcls.lib stdunk.lib libcntpr.lib ntoskrnl.lib hal.lib wmilib.lib BufferOverflowFastFailK.lib wdfldr.lib wdfdriverentry.lib ksguid.lib || exit /b 1
