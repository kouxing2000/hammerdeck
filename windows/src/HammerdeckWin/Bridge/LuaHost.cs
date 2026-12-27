using System.Collections;
using System.Globalization;
using System.Text;
using HammerdeckWin.Platform;
using KeraLua;

namespace HammerdeckWin.Bridge;

/// <summary>A native implementation: Lua arguments in, one value out (null = nil).</summary>
public delegate object? NativeImpl(NativeArgs args);

/// <summary>
/// The Windows counterpart of LuaState.swift: owns the Lua state, marshals values,
/// installs the <c>native</c> global, holds callback refs and runs the boot script.
/// Single-threaded: every call must come from the UI thread (the scheduler posts
/// there), as on macOS.
/// </summary>
/// <remarks>
/// A C# function called from Lua never raises a Lua error itself: lua_error
/// longjmps, and unwinding through managed frames is undefined. Each native returns
/// <c>true, result</c> or <c>false, message</c>, and a Lua-side wrapper (see
/// <see cref="NativeWrapper"/>) turns the second into <c>error()</c> once the C#
/// frame has returned.
/// </remarks>
public sealed class LuaHost : IDisposable
{
    private const int MaxDepth = 32;

    private readonly KeraLua.Lua _l;
    private readonly IHostLog _log;
    private readonly List<LuaFunction> _keepAlive = new();   // Lua holds raw pointers to these
    private readonly int _tracebackRef;
    private bool _disposed;

    public LuaHost(IHostLog log)
    {
        _log = log;
        _l = new KeraLua.Lua(true) { Encoding = Encoding.UTF8 };
        _l.GetGlobal("debug");
        _l.GetField(-1, "traceback");
        _tracebackRef = _l.Ref(LuaRegistry.Index);
        _l.Pop(1);
        InstallStdlibPatches();
    }

    // POSIX semantics where the shared Lua relies on them:
    //  * rename() replaces an existing target, and adapter.fileWrite's atomic
    //    write-temp-then-rename depends on it; the Windows CRT's rename() refuses,
    //    so every rewrite after the first would fail. Same contract here, through
    //    MoveFileEx(REPLACE_EXISTING).
    //  * files carry the bytes Lua wrote. The CRT's text mode turns "\n" into
    //    "\r\n", so a CSV written here would differ from one written on macOS, and
    //    the macOS reader (",(%d+)$" on each line) would miss every total in it.
    //    io.open always opens binary.
    // And, as LuaState.installSubprocessStubs does on macOS, no shell-outs from
    // Lua: os.execute / io.popen raise, naming ctx.run.
    private const string StdlibPatch = """
        local rename = ...
        os.rename = function(from, to)
            local ok, err = rename(from, to)
            if ok then return true end
            return nil, err
        end
        local open = io.open
        io.open = function(path, mode)
            mode = mode or "r"
            if not mode:find("b", 1, true) then mode = mode .. "b" end
            return open(path, mode)
        end
        local function withdrawn(name)
            return function()
                error(name .. " is withdrawn in Hammerdeck; use ctx.run (the exec capability)", 2)
            end
        end
        os.execute = withdrawn("os.execute")
        io.popen = withdrawn("io.popen")
        """;

    private void InstallStdlibPatches()
    {
        Check(_l.LoadString(StdlibPatch, "=windows/stdlib"), "stdlib patch");
        _l.PushCFunction(RawPair(args =>
        {
            var from = args.Str(0);
            var to = args.Str(1);
            for (int attempt = 1; ; attempt++)
            {
                if (Win32.MoveFileEx(from, to, Win32.MOVEFILE_REPLACE_EXISTING | Win32.MOVEFILE_WRITE_THROUGH)) return true;
                var error = new System.ComponentModel.Win32Exception();
                // A sync client or virus scanner holds a new file for a moment; wait that
                // out. A program that keeps it open (Excel) is the caller's to retry.
                bool busy = error.NativeErrorCode is Win32.ERROR_SHARING_VIOLATION or Win32.ERROR_ACCESS_DENIED;
                if (!busy || attempt == 4) throw new IOException($"{from} -> {to}: {error.Message}");
                Thread.Sleep(30);
            }
        }, "rename"));
        if (!PCall(1, 0, "stdlib patch")) throw new InvalidOperationException("stdlib patch failed");
    }

    // The `native` table: a missing name reads as nil (so the adapter's optional
    // `type(native.x) == "function"` probes work) and is logged once, so the first
    // feature that needs an unported binding names it in the log.
    private const string NativeWrapper = """
        local raw, log = ...
        local missing = {}
        native = setmetatable({}, { __index = function(t, k)
            local f = raw[k]
            if f == nil then
                if not missing[k] then
                    missing[k] = true
                    log("native." .. tostring(k) .. " is not implemented by the Windows host")
                end
                return nil
            end
            local function w(...)
                local r = table.pack(f(...))
                if r[1] then return table.unpack(r, 2, r.n) end
                error(r[2], 2)
            end
            rawset(t, k, w)
            return w
        end })
        """;

    public void InstallNative(IReadOnlyDictionary<string, NativeImpl> natives)
    {
        Check(_l.LoadString(NativeWrapper, "=windows/native"), "native wrapper");
        _l.NewTable();
        foreach (var (name, impl) in natives)
        {
            _l.PushCFunction(RawPair(impl, name));
            _l.SetField(-2, name);
        }
        _l.PushCFunction(RawPair(a => { _log.Log(a.OptStr(0) ?? ""); return null; }, "log"));
        if (!PCall(2, 0, "native install")) throw new InvalidOperationException("native install failed");
    }

    /// <summary>Run the entry script with <paramref name="appDir"/> as its argument;
    /// returns a registry ref to the table it returns (the feature registry).</summary>
    public int? Boot(string bootFile, string appDir)
    {
        var st = _l.LoadFile(bootFile);
        if (st != LuaStatus.OK)
        {
            _log.Log($"boot load failed: {_l.ToString(-1, false)}");
            _l.Pop(1);
            return null;
        }
        _l.PushString(appDir);
        if (!PCall(1, 1, "boot")) return null;
        if (_l.Type(-1) != LuaType.Table)
        {
            _l.Pop(1);
            _log.Log("boot did not return the registry table");
            return null;
        }
        return _l.Ref(LuaRegistry.Index);
    }

    /// <summary>Call <c>table[field](args...)</c> for a table held by ref; returns the first result.</summary>
    public object? CallField(int tableRef, string field, params object?[] args) =>
        CallField(tableRef, field, 1, args) is [var first] ? first : null;

    /// <summary>The same for a function with more than one result. Null when it raised, which is
    /// logged.</summary>
    public object?[]? CallField(int tableRef, string field, int results, object?[] args)
    {
        if (_disposed) return null;
        _l.RawGetInteger(LuaRegistry.Index, tableRef);
        _l.GetField(-1, field);
        _l.Remove(-2);
        foreach (var a in args) Push(_l, a, 0);
        if (!PCall(args.Length, results, field + "()")) return null;
        var values = Enumerable.Range(0, results).Select(i => ToValue(_l, i - results, 0, refFunctions: false)).ToArray();
        _l.Pop(results);
        return values;
    }

    /// <summary>A registry ref to a loaded Lua module ("platform.keyclaims").</summary>
    public int Module(string name)
    {
        _l.GetGlobal("require");
        _l.PushString(name);
        if (!PCall(1, 1, "require " + name)) throw new InvalidOperationException(LastError);
        return _l.Ref(LuaRegistry.Index);
    }

    /// <summary>Evaluate a chunk and return its first result (tests, diagnostics).</summary>
    public object? Eval(string chunk)
    {
        Check(_l.LoadString(chunk, "=eval"), "eval");
        if (!PCall(0, 1, "eval")) throw new InvalidOperationException("eval failed: " + LastError);
        var v = ToValue(_l, -1, 0, refFunctions: false);
        _l.Pop(1);
        return v;
    }

    internal void Invoke(LuaCallback cb, object?[] args)
    {
        if (_disposed || cb.Disposed) return;
        _l.RawGetInteger(LuaRegistry.Index, cb.Ref);
        foreach (var a in args) Push(_l, a, 0);
        PCall(args.Length, 0, "callback");
    }

    internal void Unref(int reference)
    {
        if (!_disposed) _l.Unref(LuaRegistry.Index, reference);
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _l.Dispose();
    }

    // --- calling into Lua ---------------------------------------------------------

    // pcall with debug.traceback as the message handler; errors are logged.
    private bool PCall(int nargs, int nresults, string what)
    {
        int fnIndex = _l.GetTop() - nargs;
        _l.RawGetInteger(LuaRegistry.Index, _tracebackRef);
        _l.Insert(fnIndex);
        var st = _l.PCall(nargs, nresults, fnIndex);
        _l.Remove(fnIndex);
        if (st == LuaStatus.OK) return true;
        var err = _l.ToString(-1, false) ?? st.ToString();
        _l.Pop(1);
        LastError = err;
        _log.Log($"{what} failed: {err}");
        return false;
    }

    /// <summary>The most recent Lua error (with traceback), for diagnostics.</summary>
    public string? LastError { get; private set; }

    private void Check(LuaStatus st, string what)
    {
        if (st == LuaStatus.OK) return;
        var err = _l.ToString(-1, false);
        _l.Pop(1);
        throw new InvalidOperationException($"{what}: {err}");
    }

    // A C function speaking the (ok, result | message) protocol.
    private LuaFunction RawPair(NativeImpl impl, string name)
    {
        LuaFunction f = state =>
        {
            var l = KeraLua.Lua.FromIntPtr(state);
            object? result;
            object?[] values = [];
            try
            {
                int n = l.GetTop();
                values = new object?[n];
                for (int i = 0; i < n; i++) values[i] = ToValue(l, i + 1, 0, refFunctions: true);
                result = impl(new NativeArgs(name, values));
            }
            catch (Exception ex)
            {
                // Nothing will call them: a native that fails has started nothing.
                foreach (var cb in values.OfType<LuaCallback>()) cb.Dispose();
                l.SetTop(0);
                l.PushBoolean(false);
                l.PushString($"native.{name}: {ex.Message}");
                return 2;
            }
            l.SetTop(0);
            l.PushBoolean(true);
            try { Push(l, result, 0); }
            catch (Exception ex) { l.SetTop(0); l.PushBoolean(false); l.PushString($"native.{name}: result: {ex.Message}"); }
            return 2;
        };
        _keepAlive.Add(f);
        return f;
    }

    // --- marshaling ---------------------------------------------------------------
    // Lua -> C#: nil null, boolean bool, integer long, float double, string string,
    // sequence List<object?>, other table Dictionary<string, object?> (an empty
    // table reads as an empty dictionary), function LuaCallback (top level only).

    private object? ToValue(KeraLua.Lua l, int idx, int depth, bool refFunctions)
    {
        if (idx < 0) idx = l.GetTop() + idx + 1;
        switch (l.Type(idx))
        {
            case LuaType.Boolean: return l.ToBoolean(idx);
            case LuaType.Number: return l.IsInteger(idx) ? (object)l.ToInteger(idx) : l.ToNumber(idx);
            case LuaType.String: return l.ToString(idx, false);
            case LuaType.Table: return depth >= MaxDepth ? null : ReadTable(l, idx, depth);
            case LuaType.Function when refFunctions:
                l.PushCopy(idx);
                return new LuaCallback(this, l.Ref(LuaRegistry.Index));
            default: return null;
        }
    }

    private object ReadTable(KeraLua.Lua l, int idx, int depth)
    {
        var entries = new List<(object Key, object? Value)>();
        l.CheckStack(4);
        l.PushNil();
        while (l.Next(idx))
        {
            object? key = l.Type(-2) switch
            {
                LuaType.Number => l.IsInteger(-2) ? (object)l.ToInteger(-2) : l.ToNumber(-2),
                LuaType.String => l.ToString(-2, false),   // already a string: no in-place conversion
                _ => null,
            };
            if (key != null) entries.Add((key, ToValue(l, l.GetTop(), depth + 1, refFunctions: false)));
            l.Pop(1);
        }

        if (entries.Count > 0 && entries.All(e => e.Key is long))
        {
            var keys = entries.Select(e => (long)e.Key).ToList();
            if (keys.Min() == 1 && keys.Max() == entries.Count)
                return entries.OrderBy(e => (long)e.Key).Select(e => e.Value).ToList();
        }
        var dict = new Dictionary<string, object?>();
        foreach (var (k, v) in entries) dict[Convert.ToString(k, CultureInfo.InvariantCulture)!] = v;
        return dict;
    }

    private static void Push(KeraLua.Lua l, object? v, int depth)
    {
        l.CheckStack(4);
        if (depth >= MaxDepth) { l.PushNil(); return; }
        switch (v)
        {
            case null: l.PushNil(); break;
            case bool b: l.PushBoolean(b); break;
            case string s: l.PushString(s); break;
            case int or long or short or byte or uint: l.PushInteger(Convert.ToInt64(v, CultureInfo.InvariantCulture)); break;
            case double or float or decimal: l.PushNumber(Convert.ToDouble(v, CultureInfo.InvariantCulture)); break;
            case LuaCallback cb: l.RawGetInteger(LuaRegistry.Index, cb.Ref); break;
            case IDictionary dict:
                l.NewTable();
                foreach (DictionaryEntry e in dict)
                {
                    Push(l, e.Key, depth + 1);
                    Push(l, e.Value, depth + 1);
                    l.SetTable(-3);
                }
                break;
            case IEnumerable seq:
                l.NewTable();
                long i = 1;
                foreach (var item in seq)
                {
                    Push(l, item, depth + 1);
                    l.RawSetInteger(-2, i++);
                }
                break;
            default: l.PushString(v.ToString() ?? ""); break;
        }
    }
}

/// <summary>A Lua function held by a native until it is disposed.</summary>
public sealed class LuaCallback : IDisposable
{
    private readonly LuaHost _host;

    internal LuaCallback(LuaHost host, int reference)
    {
        _host = host;
        Ref = reference;
    }

    internal int Ref { get; }
    internal bool Disposed { get; private set; }

    public void Invoke(params object?[] args) => _host.Invoke(this, args);

    public void Dispose()
    {
        if (Disposed) return;
        Disposed = true;
        _host.Unref(Ref);
    }
}

public sealed class NativeArgs(string name, object?[] values)
{
    public string Name => name;
    public int Count => values.Length;
    public object? this[int i] => i < values.Length ? values[i] : null;

    public string Str(int i) => this[i] as string ?? throw Bad(i, "string");
    public string? OptStr(int i) => this[i] as string;

    public double Num(int i) => this[i] switch { long l => l, double d => d, _ => throw Bad(i, "number") };
    public double OptNum(int i, double fallback) => this[i] switch { long l => l, double d => d, _ => fallback };
    public long Int(int i) => this[i] switch { long l => l, double d => (long)d, _ => throw Bad(i, "integer") };

    public LuaCallback Fn(int i) => this[i] as LuaCallback ?? throw Bad(i, "function");

    public IReadOnlyDictionary<string, object?> Map(int i) => this[i] switch
    {
        Dictionary<string, object?> d => d,
        List<object?> { Count: 0 } => new Dictionary<string, object?>(),
        _ => throw Bad(i, "table"),
    };

    private ArgumentException Bad(int i, string want) =>
        new($"argument #{i + 1} must be a {want}, got {this[i]?.GetType().Name ?? "nil"}");
}
