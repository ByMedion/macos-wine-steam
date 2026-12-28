/*
 * steamwebhelper.exe wrapper for Steam under Wine on macOS.
 *
 * Steam's UI is Chromium (steamwebhelper.exe). Under Wine's macOS driver it
 * renders a black window unless Chromium runs its GPU/compositor work inside
 * the browser process. Steam's own -cef-* launch options don't reach far
 * enough, so run.command renames the real helper to steamwebhelper_real.exe
 * and puts this wrapper in its place. It starts the real helper with Steam's
 * arguments plus extra flags, and mirrors its lifetime and exit code.
 *
 * Flags are only added to the main browser process (no --type=...). Chromium
 * launches its child processes through this same exe, and those pass through
 * untouched. Override the flags with the MERLOT_WEBHELPER_FLAGS environment
 * variable (Wine passes the macOS environment through).
 *
 * Build: x86_64-w64-mingw32-gcc -O2 -municode -mwindows -o steamwebhelper.exe wrapper.c
 */
#include <windows.h>
#include <wchar.h>

#define DEFAULT_FLAGS L"--in-process-gpu --disable-gpu"
#define REAL_NAME L"steamwebhelper_real.exe"

/* Everything after argv[0] in the raw command line, as Windows quoted it. */
static const WCHAR *args_tail(const WCHAR *cmd)
{
    if (*cmd == L'"') {
        cmd++;
        while (*cmd && *cmd != L'"') cmd++;
        if (*cmd) cmd++;
    } else {
        while (*cmd && *cmd != L' ' && *cmd != L'\t') cmd++;
    }
    while (*cmd == L' ' || *cmd == L'\t') cmd++;
    return cmd;
}

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE prev, LPWSTR unused, int show)
{
    WCHAR real[MAX_PATH];
    WCHAR flags[1024];
    DWORD n;
    WCHAR *slash;
    const WCHAR *tail;
    const WCHAR *extra = L"";
    WCHAR *cmdline;
    size_t len;
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    HANDLE job;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits;
    DWORD code = 1;

    (void)inst; (void)prev; (void)unused; (void)show;

    n = GetModuleFileNameW(NULL, real, MAX_PATH);
    if (n == 0 || n >= MAX_PATH) return 1;
    slash = wcsrchr(real, L'\\');
    if (!slash || (size_t)(slash - real) + 1 + wcslen(REAL_NAME) >= MAX_PATH) return 1;
    wcscpy(slash + 1, REAL_NAME);

    tail = args_tail(GetCommandLineW());
    if (!wcsstr(tail, L"--type=")) {
        n = GetEnvironmentVariableW(L"MERLOT_WEBHELPER_FLAGS", flags, 1024);
        extra = (n > 0 && n < 1024) ? flags : DEFAULT_FLAGS;
    }

    len = wcslen(real) + wcslen(tail) + wcslen(extra) + 8;
    cmdline = (WCHAR *)HeapAlloc(GetProcessHeap(), 0, len * sizeof(WCHAR));
    if (!cmdline) return 1;
    _snwprintf(cmdline, len, L"\"%ls\" %ls%ls%ls", real, tail, *extra ? L" " : L"", extra);
    cmdline[len - 1] = 0;

    /* Kill the real helper if Steam kills this wrapper. */
    job = CreateJobObjectW(NULL, NULL);
    if (job) {
        ZeroMemory(&limits, sizeof(limits));
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits));
    }

    ZeroMemory(&si, sizeof(si));
    si.cb = sizeof(si);
    GetStartupInfoW(&si);
    if (!CreateProcessW(real, cmdline, NULL, NULL, TRUE, CREATE_SUSPENDED, NULL, NULL, &si, &pi))
        return 1;
    if (job) AssignProcessToJobObject(job, pi.hProcess);
    ResumeThread(pi.hThread);
    CloseHandle(pi.hThread);

    WaitForSingleObject(pi.hProcess, INFINITE);
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hProcess);
    return (int)code;
}
