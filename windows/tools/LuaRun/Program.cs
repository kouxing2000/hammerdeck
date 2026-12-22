// LuaRun: a lua.exe stand-in built on the Lua 5.4 that KeraLua ships (the same
// engine the Windows host embeds), for running the shared headless suite on
// Windows. From the repo root:
//
//   windows\tools\LuaRun\bin\Debug\net10.0\LuaRun.exe test/run.lua [case-filter]
//
// The suite discovers its cases with `ls` / `find` through io.popen, which on
// Windows would reach cmd.exe; io.popen is re-pointed at Git Bash here (read mode
// only). Dev tooling, never part of the host.

using System.Diagnostics;
using System.Text;
using KeraLua;

if (args.Length == 0)
{
    Console.Error.WriteLine("usage: LuaRun <script.lua> [args...]");
    return 2;
}

var bash = Environment.GetEnvironmentVariable("LUARUN_BASH")
    ?? new[] { @"C:\Program Files\Git\bin\bash.exe", @"C:\Program Files (x86)\Git\bin\bash.exe" }.FirstOrDefault(File.Exists);

using var lua = new Lua(true) { Encoding = Encoding.UTF8 };

// arg table, as lua.exe builds it
lua.NewTable();
for (int i = 0; i < args.Length; i++)
{
    lua.PushString(args[i]);
    lua.RawSetInteger(-2, i);
}
lua.SetGlobal("arg");

// (cmd) -> stdout, exit code  |  nil, message
LuaFunction capture = state =>
{
    var l = Lua.FromIntPtr(state);
    var cmd = l.ToString(1, false);
    if (bash == null) { l.PushNil(); l.PushString("LuaRun: Git Bash not found (set LUARUN_BASH)"); return 2; }
    try
    {
        var psi = new ProcessStartInfo(bash) { RedirectStandardOutput = true, UseShellExecute = false, StandardOutputEncoding = Encoding.UTF8 };
        psi.ArgumentList.Add("-c");
        psi.ArgumentList.Add(cmd);
        using var p = Process.Start(psi)!;
        var output = p.StandardOutput.ReadToEnd();
        p.WaitForExit();
        l.PushString(output.Replace("\r\n", "\n"));
        l.PushInteger(p.ExitCode);
        return 2;
    }
    catch (Exception ex)
    {
        l.PushNil();
        l.PushString("LuaRun: " + ex.Message);
        return 2;
    }
};
lua.PushCFunction(capture);
lua.SetGlobal("__luarun_capture");

const string PopenShim = """
    local capture = __luarun_capture
    __luarun_capture = nil
    io.popen = function(cmd, mode)
        assert(mode == nil or mode == "r", "LuaRun: io.popen supports read mode only")
        local out, code = capture(cmd)
        if not out then return nil, code end
        local pos = 1
        local f = {}
        local function nextLine()
            if pos > #out then return nil end
            local s = out:find("\n", pos, true)
            local line
            if s then line, pos = out:sub(pos, s - 1), s + 1
            else line, pos = out:sub(pos), #out + 1 end
            return line
        end
        function f:lines() return nextLine end
        function f:read(fmt)
            if fmt == "a" or fmt == "*a" then
                local rest = out:sub(pos); pos = #out + 1; return rest
            end
            return nextLine()
        end
        function f:close() return code == 0, "exit", code end
        return f
    end
    """;
if (lua.DoString(PopenShim))
{
    Console.Error.WriteLine(lua.ToString(-1, false));
    return 1;
}

lua.GetGlobal("debug");
lua.GetField(-1, "traceback");
lua.Remove(-2);
int handler = lua.GetTop();
if (lua.LoadFile(args[0]) != LuaStatus.OK)
{
    Console.Error.WriteLine(lua.ToString(-1, false));
    return 1;
}
for (int i = 1; i < args.Length; i++) lua.PushString(args[i]);
if (lua.PCall(args.Length - 1, 0, handler) != LuaStatus.OK)
{
    Console.Error.WriteLine(lua.ToString(-1, false));
    return 1;
}
return 0;
