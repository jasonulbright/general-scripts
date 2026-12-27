using namespace System.Management.Automation.Language
<#
  PSFuse prototype: fuse a pure PowerShell pipeline into one compiled C# loop.

  Supported stages (anything else => the whole pipeline falls back to the stock engine):
    Where-Object   { expr }
    ForEach-Object { expr }
    Select-Object  -First n / -Skip n / -Property a,b / -ExpandProperty a
    Sort-Object    [prop,...] [-Descending]
    Group-Object   prop[,prop...] [-NoElement]   (groups come out as PSObjects typed GroupInfo)
    Measure-Object [-Property p] [-Sum -Average -Maximum -Minimum]   (real GenericMeasureInfo)
  Supported expression subset inside the scriptblocks:
    $_ / $PSItem, property access, literals, caller variables (read-only), ( ), $( ),
    "double-quoted $interpolated $($_.Strings)" (here-strings and unicode escapes fall back),
    -eq -ne -gt -ge -lt -le -like -notlike -match -notmatch -contains -notcontains -in -notin
    -and -or -not !  + - * / %   and  .ToUpper() .ToLower() .Trim() .ToString() .Contains() .StartsWith() .EndsWith()

  Safety net: if the fused code throws for ANY reason (type surprise, divide by zero, ...)
  the pipeline is re-run on the stock engine, so errors and odd cases behave natively.
  Pipelines are pure here (no side effects), so the re-run is safe.
#>

$script:RuntimeCs = @'
using System;
using System.Collections;
using System.Collections.Generic;
using System.Collections.Concurrent;
using System.Globalization;
using System.Linq;
using System.Linq.Expressions;
using System.Management.Automation;
using System.Text.RegularExpressions;

namespace FuseRT {
  public class Bail : Exception { public Bail(string m) : base(m) {} }


  // Carries the input array into the compiled loop. PowerShell copies an object[] argument when it calls a .NET
  // method (about 40 ms per million items), but it stores an array in a field of a plain object without a copy.
  public sealed class FuseInput { public object Data; }

  public static class R {
    static readonly CultureInfo Inv = CultureInfo.InvariantCulture;
    static readonly ConcurrentDictionary<string, WildcardPattern> Wild = new ConcurrentDictionary<string, WildcardPattern>();
    static readonly ConcurrentDictionary<string, Regex> Rx = new ConcurrentDictionary<string, Regex>();

    public static bool IsTrue(object o) { if (o is bool b) return b; return LanguagePrimitives.IsTrue(o); }

    static bool IsEnum(object o) {
      if (o == null || o is string) return false;
      if (o is PSObject p) o = p.BaseObject;
      if (o is string || o is IDictionary) return false;
      return o is IEnumerable;
    }
    public static void NoEnum(object o) { if (IsEnum(o)) throw new Bail("enumerable result"); }

    // The engine answers these names on every object, null included, so an absent one is not simply $null.
    static readonly HashSet<string> Special = new HashSet<string>(StringComparer.OrdinalIgnoreCase) {
      "Count", "Length", "Keys", "Values", "IsReadOnly", "IsFixedSize", "IsSynchronized", "SyncRoot",
      "PSObject", "PSBase", "PSAdapted", "PSExtended", "PSTypeNames" };
    static object Missing(string name) { if (Special.Contains(name)) throw new Bail("special member " + name); return null; }

    // Fast path for note properties of PSObjects (pscustomobject, Select-Object and Group-Object results):
    // read the instance member table directly instead of the integrating Properties collection.
    // Anything else (missing name, other member kinds, AutomationNull) uses the original lookup below.
    static readonly Func<object, object> GetInstanceMembers = MakeInstanceMembersGetter();
    static Func<object, System.Collections.Specialized.OrderedDictionary> GetMembersTable;
    static readonly ConcurrentDictionary<string, int> Slots = new ConcurrentDictionary<string, int>(StringComparer.OrdinalIgnoreCase);

    static Func<object, object> MakeInstanceMembersGetter() {
      try {
        var f = typeof(PSObject).GetField("_instanceMembers", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance);
        if (f == null) return null;
        var p = System.Linq.Expressions.Expression.Parameter(typeof(object));
        return System.Linq.Expressions.Expression.Lambda<Func<object, object>>(
          System.Linq.Expressions.Expression.Convert(System.Linq.Expressions.Expression.Field(System.Linq.Expressions.Expression.Convert(p, typeof(PSObject)), f), typeof(object)), p).Compile();
      } catch (Exception) { return null; }
    }

    static bool TryFastProp(PSObject pso, string name, out object value) {
      value = null;
      if (GetInstanceMembers == null) return false;
      object im;
      try { im = GetInstanceMembers(pso); } catch (Exception) { return false; }
      if (im == null) return false;
      var getTable = GetMembersTable;
      if (getTable == null) {
        try {
          var mp = im.GetType().GetProperty("Members", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Public | System.Reflection.BindingFlags.Instance);
          if (mp == null || mp.PropertyType != typeof(System.Collections.Specialized.OrderedDictionary)) return false;
          var q = System.Linq.Expressions.Expression.Parameter(typeof(object));
          getTable = System.Linq.Expressions.Expression.Lambda<Func<object, System.Collections.Specialized.OrderedDictionary>>(
            System.Linq.Expressions.Expression.Property(System.Linq.Expressions.Expression.Convert(q, im.GetType()), mp), q).Compile();
        } catch (Exception) { return false; }
        GetMembersTable = getTable;
      }
      var od = getTable(im);
      PSMemberInfo m = null;
      int idx;
      if (!Slots.TryGetValue(name, out idx)) idx = -1;
      if (idx >= 0 && idx < od.Count) {
        var cand = od[idx] as PSMemberInfo;
        if (cand != null && string.Equals(cand.Name, name, StringComparison.OrdinalIgnoreCase)) m = cand;
      }
      if (m == null) {
        m = od[name] as PSMemberInfo;
        if (m == null) return false;
        // Remember the position of this name, so the next object with the same layout can read it
        // by position. The position is only used when the name there still matches.
        for (int j = 0; j < od.Count; j++) {
          var c = od[j] as PSMemberInfo;
          if (c != null && string.Equals(c.Name, name, StringComparison.OrdinalIgnoreCase)) { Slots[name] = j; break; }
        }
      }
      if (!(m is PSNoteProperty)) return false;
      object v = m.Value;
      if (v == null || ReferenceEquals(v, System.Management.Automation.Internal.AutomationNull.Value)) return false;
      value = v;
      return true;
    }

    public static object Prop(object o, string name) {
      if (o == null) return Missing(name);
      if (o is PSObject fastPso && TryFastProp(fastPso, name, out object fastValue)) return fastValue;
      object bo = o is PSObject pp ? pp.BaseObject : o;
      if (bo is IDictionary d) {
        if (d.Contains(name)) return d[name];
        return Missing(name);
      }
      if (bo is Array arr && name.Equals("Length", StringComparison.OrdinalIgnoreCase)) return arr.Length;
      if (bo is ICollection col && name.Equals("Count", StringComparison.OrdinalIgnoreCase)) return col.Count;
      if (bo is IEnumerable && !(bo is string)) throw new Bail("member enumeration");
      var pso = o as PSObject ?? PSObject.AsPSObject(o);
      var pr = pso.Properties[name];
      if (pr == null) return Missing(name);
      object val = pr.Value;
      // "$x = if ($false) { 1 }" stores AutomationNull, which operators treat as an empty collection, not as $null.
      if (ReferenceEquals(val, System.Management.Automation.Internal.AutomationNull.Value)) throw new Bail("AutomationNull property value");
      return val;
    }

    // ---- comparison (PowerShell semantics via LanguagePrimitives) ----
    static int Cmp(object a, object b) {
      if (a is int x && b is int y) return x < y ? -1 : (x > y ? 1 : 0);
      if (IsEnum(a)) throw new Bail("array on left of comparison");
      return LanguagePrimitives.Compare(a, b, true, Inv);
    }
    public static bool Eq(object a, object b) {
      if (a is int x && b is int y) return x == y;
      if (IsEnum(a)) throw new Bail("array on left of -eq");
      return LanguagePrimitives.Equals(a, b, true, Inv);
    }
    public static bool Ne(object a, object b) { return !Eq(a, b); }
    public static bool Gt(object a, object b) { return Cmp(a, b) > 0; }
    public static bool Ge(object a, object b) { return Cmp(a, b) >= 0; }
    public static bool Lt(object a, object b) { return Cmp(a, b) < 0; }
    public static bool Le(object a, object b) { return Cmp(a, b) <= 0; }

    public static object Expand(object o, string name) {
      object v = Prop(o, name);
      if (v == null) throw new Bail("null or missing expanded property");
      return v;
    }

    static string Str(object o) { return LanguagePrimitives.ConvertTo<string>(o); }
    public static bool Like(object a, object b) {
      if (IsEnum(a)) throw new Bail("array on left of -like");
      var pat = Str(b);
      var w = Wild.GetOrAdd(pat, p => new WildcardPattern(p, WildcardOptions.IgnoreCase | WildcardOptions.CultureInvariant));
      return w.IsMatch(Str(a));
    }
    public static bool NotLike(object a, object b) { return !Like(a, b); }
    public static bool Match(object a, object b) {
      if (IsEnum(a)) throw new Bail("array on left of -match");
      var pat = Str(b);
      var r = Rx.GetOrAdd(pat, p => new Regex(p, RegexOptions.IgnoreCase | RegexOptions.CultureInvariant));
      return r.IsMatch(Str(a));
    }
    public static bool NotMatch(object a, object b) { return !Match(a, b); }
    public static bool Contains(object coll, object item) {
      if (coll == null) return false;
      if (coll is PSObject p) coll = p.BaseObject;
      if (coll is string || !(coll is IEnumerable)) return Eq(coll, item);
      foreach (var e in (IEnumerable)coll) if (Eq(e, item)) return true;
      return false;
    }
    public static bool NotContains(object coll, object item) { return !Contains(coll, item); }
    public static bool In(object item, object coll) { return Contains(coll, item); }
    public static bool NotIn(object item, object coll) { return !Contains(coll, item); }

    // ---- arithmetic: int/long/double only, everything else bails to the stock engine ----
    static bool IsInt(object o) { return o is int || o is long; }
    static bool IsNum(object o) { return o is int || o is long || o is double; }
    static object Narrow(long v) { return (v >= int.MinValue && v <= int.MaxValue) ? (object)(int)v : (object)v; }
    public static object Add(object a, object b) {
      if (a is int x && b is int y) { long r = (long)x + y; return Narrow(r); }
      if (a is string s) return s + Str(b);
      if (IsInt(a) && IsInt(b)) { try { return Narrow(checked(Convert.ToInt64(a) + Convert.ToInt64(b))); } catch (OverflowException) { return Convert.ToDouble(a) + Convert.ToDouble(b); } }
      if (IsNum(a) && IsNum(b)) return Convert.ToDouble(a) + Convert.ToDouble(b);
      throw new Bail("unsupported +");
    }
    public static object Sub(object a, object b) {
      if (a is int x && b is int y) { long r = (long)x - y; return Narrow(r); }
      if (IsInt(a) && IsInt(b)) { try { return Narrow(checked(Convert.ToInt64(a) - Convert.ToInt64(b))); } catch (OverflowException) { return Convert.ToDouble(a) - Convert.ToDouble(b); } }
      if (IsNum(a) && IsNum(b)) return Convert.ToDouble(a) - Convert.ToDouble(b);
      throw new Bail("unsupported -");
    }
    public static object Mul(object a, object b) {
      if (a is int x && b is int y) { long r = (long)x * y; return Narrow(r); }
      if (IsInt(a) && IsInt(b)) { try { return Narrow(checked(Convert.ToInt64(a) * Convert.ToInt64(b))); } catch (OverflowException) { return Convert.ToDouble(a) * Convert.ToDouble(b); } }
      if (IsNum(a) && IsNum(b)) return Convert.ToDouble(a) * Convert.ToDouble(b);
      throw new Bail("unsupported *");
    }
    public static object Div(object a, object b) {
      if (IsInt(a) && IsInt(b)) {
        long x = Convert.ToInt64(a), y = Convert.ToInt64(b);
        if (y == 0) throw new Bail("divide by zero");
        if (x % y == 0) return Narrow(x / y);
        return (double)x / (double)y;
      }
      if (IsNum(a) && IsNum(b)) { double y = Convert.ToDouble(b); if (y == 0) throw new Bail("divide by zero"); return Convert.ToDouble(a) / y; }
      throw new Bail("unsupported /");
    }
    public static object Rem(object a, object b) {
      if (IsInt(a) && IsInt(b)) { long y = Convert.ToInt64(b); if (y == 0) throw new Bail("divide by zero"); return Narrow(Convert.ToInt64(a) % y); }
      throw new Bail("unsupported %");
    }
    public static object Neg(object a) {
      if (a is int x) return Narrow(-(long)x);
      if (a is long l && l != long.MinValue) return Narrow(-l);
      if (a is double d) return -d;
      throw new Bail("unsupported unary -");
    }

    // ---- whitelisted methods ----
    public static object M0(object o, string name) {
      if (o is PSObject p) o = p.BaseObject;
      if (o is string s) {
        switch (name) {
          case "ToUpper": return s.ToUpper();
          case "ToLower": return s.ToLower();
          case "Trim": return s.Trim();
          case "ToString": return s;
        }
      }
      if (name == "ToString" && (o is int || o is long)) return Convert.ToString(o, Inv);
      throw new Bail("unsupported method " + name);
    }
    public static object M1(object o, string name, object arg) {
      if (o is PSObject p) o = p.BaseObject;
      if (o is string s && arg is string t) {
        switch (name) {
          case "Contains": return s.Contains(t);
          case "StartsWith": return s.StartsWith(t);
          case "EndsWith": return s.EndsWith(t);
        }
      }
      throw new Bail("unsupported method " + name);
    }

    // ---- string interpolation: value -> string the way "$x" does it (simple types only) ----
    public static string S(object o) {
      if (o == null) return "";
      if (o is PSObject p) o = p.BaseObject;
      if (o is string s) return s;
      if (o is IDictionary) throw new Bail("dictionary in string");
      if (o is IEnumerable e) {
        var parts = new List<string>();
        foreach (var x in e) parts.Add(S(x));
        return string.Join(" ", parts);
      }
      if (o is bool || o is int || o is long || o is double || o is decimal || o is char || o is DateTime || o is Enum)
        return LanguagePrimitives.ConvertTo<string>(o);
      throw new Bail("unsupported type in string: " + o.GetType().Name);
    }

    // ---- Group-Object ----
    // S() keeps 15 digits of a double, which merges keys that stock keeps apart.
    static string KeyText(object v) { return v is double d ? d.ToString("R", Inv) : S(v); }
    sealed class GrpAcc { public string Name; public ArrayList Values; public List<object> Items = new List<object>(); }
    public static List<object> Group(List<object> l, string[] props, bool noElement) {
      var order = new List<GrpAcc>();
      var map = new Dictionary<string, GrpAcc>();
      var kinds = new Type[props.Length];
      var sb = new System.Text.StringBuilder();
      foreach (var item in l) {
        var vals = new object[props.Length];
        sb.Clear();
        for (int k = 0; k < props.Length; k++) {
          object v = Prop(item, props[k]);
          if (v is PSObject pv) v = pv.BaseObject;
          if (v == null) throw new Bail("null group key");
          if (!(v is string || v is int || v is long || v is double || v is bool)) throw new Bail("group key type " + v.GetType().Name);
          if (kinds[k] == null) kinds[k] = v.GetType(); else if (kinds[k] != v.GetType()) throw new Bail("mixed group key types");
          vals[k] = v;
          sb.Append(KeyText(v).ToLowerInvariant()).Append('\u0001');
        }
        string key = sb.ToString();
        GrpAcc g;
        if (!map.TryGetValue(key, out g)) {
          g = new GrpAcc { Values = new ArrayList(vals), Name = string.Join(", ", vals.Select(KeyText)) };
          map[key] = g; order.Add(g);
        }
        g.Items.Add(item);
      }
      // stock Group-Object emits groups sorted by key value (case-insensitive), not in first-seen order
      order.Sort((x, y) => {
        for (int k = 0; k < props.Length; k++) {
          int c = LanguagePrimitives.Compare(x.Values[k], y.Values[k], true, Inv);
          if (c != 0) return c;
        }
        return 0;
      });
      var res = new List<object>(order.Count);
      foreach (var g in order) {
        var r = new PSObject();
        r.TypeNames.Insert(0, noElement ? "Microsoft.PowerShell.Commands.GroupInfoNoElement" : "Microsoft.PowerShell.Commands.GroupInfo");
        var coll = new System.Collections.ObjectModel.Collection<PSObject>();
        if (!noElement) foreach (var it in g.Items) coll.Add(PSObject.AsPSObject(it));
        r.Properties.Add(new PSNoteProperty("Values", g.Values));
        r.Properties.Add(new PSNoteProperty("Count", g.Items.Count));
        r.Properties.Add(new PSNoteProperty("Group", coll));
        r.Properties.Add(new PSNoteProperty("Name", g.Name));
        res.Add(r);
      }
      return res;
    }

    // ---- Measure-Object (single property or the items themselves; numeric only) ----
    // GenericMeasureInfo lives in Microsoft.PowerShell.Commands.Utility.dll, which generated code does not
    // reference, so build the real type reflectively (once per Measure-Object, negligible).
    static void SetM(object r, string name, object value) { r.GetType().GetProperty(name).SetValue(r, value); }
    public static List<object> Measure(List<object> l, string prop, bool sum, bool avg, bool max, bool min) {
      Type mt = null;
      foreach (var a in AppDomain.CurrentDomain.GetAssemblies()) { mt = a.GetType("Microsoft.PowerShell.Commands.GenericMeasureInfo"); if (mt != null) break; }
      if (mt == null) throw new Bail("GenericMeasureInfo not found");
      object r = Activator.CreateInstance(mt);
      SetM(r, "Count", l.Count);
      if (prop != null) SetM(r, "Property", prop);
      double s = 0, mx = double.NegativeInfinity, mn = double.PositiveInfinity;
      foreach (var item in l) {
        object v = prop == null ? item : Prop(item, prop);
        if (v is PSObject pv) v = pv.BaseObject;
        if (v == null) throw new Bail(prop == null ? "null measure item" : "missing property");
        if (sum || avg || max || min) {
          if (!(v is int || v is long || v is double)) throw new Bail("non-numeric measure value");
          double d = Convert.ToDouble(v);
          s += d; if (d > mx) mx = d; if (d < mn) mn = d;
        }
      }
      if ((sum || avg || max || min) && l.Count == 0) throw new Bail("empty measure");
      if (sum) SetM(r, "Sum", s);
      if (avg) SetM(r, "Average", s / l.Count);
      if (max) SetM(r, "Maximum", mx);
      if (min) SetM(r, "Minimum", mn);
      return new List<object> { r };
    }

    // ---- Select-Object / Sort-Object helpers ----
    public static object SelectProps(object o, string[] names) {
      var r = new PSObject();
      // stock uses the object's first PowerShell type name (so GroupInfo-typed PSObjects keep theirs)
      r.TypeNames.Insert(0, "Selected." + (o == null ? "System.Object" : PSObject.AsPSObject(o).TypeNames[0]));
      // stock names the new property as the source object declares it, not as the pipeline text spells it
      object bo = o is PSObject pp ? pp.BaseObject : o;
      bool plain = bo != null && (bo is string || !(bo is IEnumerable));
      foreach (var n in names) {
        var pr = plain ? PSObject.AsPSObject(o).Properties[n] : null;
        r.Properties.Add(pr != null && !ReferenceEquals(pr.Value, System.Management.Automation.Internal.AutomationNull.Value) ? new PSNoteProperty(pr.Name, pr.Value) : new PSNoteProperty(n, Prop(o, n)));
      }
      return r;
    }
    public static List<object> Sort(List<object> l, string[] props, bool desc) {
      // NOTE: stock Sort-Object is not stable on ties; no index tie-break here so equal keys
      // end up in whatever order the same introsort produces for the same input.
      if (props.Length == 0) {
        var arr0 = l.ToArray();
        Array.Sort(arr0, (a, b) => { int r = LanguagePrimitives.Compare(a, b, true, Inv); return desc ? -r : r; });
        return new List<object>(arr0);
      }
      var rows = l.Select(v => new KeyValuePair<object, object[]>(v, props.Select(n => Prop(v, n)).ToArray())).ToArray();
      Array.Sort(rows, (p, q) => {
        for (int k = 0; k < props.Length; k++) {
          int r = LanguagePrimitives.Compare(p.Value[k], q.Value[k], true, Inv);
          if (r != 0) return desc ? -r : r;
        }
        return 0;
      });
      return rows.Select(r => r.Key).ToList();
    }
  }
}
'@

# Case-sensitive: two pipelines can differ only in the case of a string literal.
$script:Cache = [System.Collections.Generic.Dictionary[string,object]]::new([System.StringComparer]::Ordinal)
$script:RuntimeAssembly = $null

function Initialize-FuseRuntime {
    if ($script:RuntimeAssembly) { return }
    if (-not ('FuseRT.R' -as [type])) {
        # Compile the runtime to a DLL on disk so generated code can reference it (Add-Type cannot reference an in-memory assembly).
        $h = [System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($script:RuntimeCs))).Replace('-', '').Substring(0, 12)
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) 'psfuse'
        $null = New-Item -ItemType Directory -Force $dir
        # One file for each process, never reused: nothing persists as a cache. A loaded file stays locked until
        # its process ends, so a later run deletes the files of finished processes and skips the locked ones.
        foreach ($old in Get-ChildItem -LiteralPath $dir -Filter 'FuseRT_*' -File -ErrorAction SilentlyContinue) {
            Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue
        }
        $dll = Join-Path $dir ("FuseRT_{0}_{1}_{2}.dll" -f $h, $PID, [guid]::NewGuid().ToString('N'))
        Add-Type -TypeDefinition $script:RuntimeCs -Language CSharp -OutputAssembly $dll -OutputType Library
        Add-Type -Path $dll
    }
    $script:RuntimeAssembly = ([type]'FuseRT.R').Assembly
}

class FuseUnsupported : System.Exception { FuseUnsupported([string]$m) : base($m) {} }

function Get-CsString([string]$s) {
    $sb = [System.Text.StringBuilder]::new('"')
    foreach ($ch in $s.ToCharArray()) {
        switch ($ch) {
            '"'  { [void]$sb.Append('\"') }
            '\'  { [void]$sb.Append('\\') }
            "`n" { [void]$sb.Append('\n') }
            "`r" { [void]$sb.Append('\r') }
            "`t" { [void]$sb.Append('\t') }
            default { if ([int]$ch -lt 32 -or [int]$ch -gt 126) { [void]$sb.Append(('\u{0:x4}' -f [int]$ch)) } else { [void]$sb.Append($ch) } }
        }
    }
    [void]$sb.Append('"'); $sb.ToString()
}

# Process backtick escapes and "" inside the literal part of a double-quoted string.
function Convert-DqLiteral([string]$s) {
    $sb = [System.Text.StringBuilder]::new()
    for ($i = 0; $i -lt $s.Length; $i++) {
        $c = $s[$i]
        if ($c -eq '`') {
            if ($i + 1 -ge $s.Length) { throw [FuseUnsupported]::new('dangling backtick') }
            $i++; $n = $s[$i]
            switch -CaseSensitive ($n) {
                'n' { [void]$sb.Append("`n") } 't' { [void]$sb.Append("`t") } 'r' { [void]$sb.Append("`r") }
                '0' { [void]$sb.Append([char]0) } 'a' { [void]$sb.Append([char]7) } 'b' { [void]$sb.Append([char]8) }
                'f' { [void]$sb.Append([char]12) } 'v' { [void]$sb.Append([char]11) } 'e' { [void]$sb.Append([char]27) }
                'u' { throw [FuseUnsupported]::new('unicode escape in string') }
                default { [void]$sb.Append($n) }
            }
        } elseif ($c -eq '"' -and $i + 1 -lt $s.Length -and $s[$i + 1] -eq '"') { [void]$sb.Append('"'); $i++ }
        else { [void]$sb.Append($c) }
    }
    $sb.ToString()
}

# Expression result: @{ C = <c# code>; T = 'bool' | 'object' }
function New-X($code, $type) { @{ C = $code; T = $type } }
function ConvertTo-FuseBool($x) { if ($x.T -eq 'bool') { $x.C } else { "R.IsTrue($($x.C))" } }
function ConvertTo-FuseObject($x)  { if ($x.T -eq 'bool') { "((object)($($x.C)))" } else { $x.C } }

$script:BinOps = @{
    Ieq='Eq'; Ine='Ne'; Igt='Gt'; Ige='Ge'; Ilt='Lt'; Ile='Le'
    Ilike='Like'; Inotlike='NotLike'; Imatch='Match'; Inotmatch='NotMatch'
    Icontains='Contains'; Inotcontains='NotContains'; Iin='In'; Inotin='NotIn'
}
$script:ArithOps = @{ Plus='Add'; Minus='Sub'; Multiply='Mul'; Divide='Div'; Rem='Rem' }

function ConvertTo-FuseExpr($ast, $ctx) {
    switch ($true) {
        ($ast -is [ParenExpressionAst]) {
            return ConvertTo-FuseExpr $ast.Pipeline $ctx
        }
        ($ast -is [SubExpressionAst]) {
            $st = $ast.SubExpression.Statements
            if ($ast.SubExpression.Traps -or $st.Count -ne 1 -or $st[0] -isnot [PipelineAst]) { throw [FuseUnsupported]::new('complex $( ) block') }
            return ConvertTo-FuseExpr $st[0] $ctx
        }
        ($ast -is [ExpandableStringExpressionAst]) {
            if ($ast.StringConstantType -ne 'DoubleQuoted') { throw [FuseUnsupported]::new('here-string') }
            $text = $ast.Extent.Text; $base = $ast.Extent.StartOffset
            $pieces = [System.Collections.Generic.List[string]]::new()
            $pos = 1                                   # skip the opening quote
            foreach ($n in ($ast.NestedExpressions | Sort-Object { $_.Extent.StartOffset })) {
                $s = $n.Extent.StartOffset - $base; $e = $n.Extent.EndOffset - $base
                if ($s -gt $pos) { $pieces.Add((Get-CsString (Convert-DqLiteral $text.Substring($pos, $s - $pos)))) }
                $x = ConvertTo-FuseExpr $n $ctx
                $pieces.Add("R.S($(ConvertTo-FuseObject $x))")
                $pos = $e
            }
            $end = $text.Length - 1                    # before the closing quote
            if ($end -gt $pos) { $pieces.Add((Get-CsString (Convert-DqLiteral $text.Substring($pos, $end - $pos)))) }
            if ($pieces.Count -eq 0) { $pieces.Add('""') }
            return New-X "((object)string.Concat(new string[] { $($pieces -join ', ') }))" 'object'
        }
        ($ast -is [PipelineAst]) {
            if ($ast.PipelineElements.Count -ne 1 -or $ast.PipelineElements[0] -isnot [CommandExpressionAst]) { throw [FuseUnsupported]::new('nested pipeline') }
            return ConvertTo-FuseExpr $ast.PipelineElements[0].Expression $ctx
        }
        ($ast -is [StringConstantExpressionAst]) {
            $name = "c$($ctx.Consts.Count)"; $ctx.Consts.Add("static readonly object $name = $(Get-CsString $ast.Value);")
            return New-X $name 'object'
        }
        ($ast -is [ConstantExpressionAst]) {
            $v = $ast.Value
            $lit = switch ($v.GetType().Name) {
                'Int32'  { "(object)$v" }
                'Int64'  { "(object)${v}L" }
                'Double' { $t = $v.ToString('R', [cultureinfo]::InvariantCulture); if ($t -notmatch '[.EeNn]') { $t += '.0' }; "(object)${t}d" }
                default  { throw [FuseUnsupported]::new("constant type $($v.GetType().Name)") }
            }
            $name = "c$($ctx.Consts.Count)"; $ctx.Consts.Add("static readonly object $name = $lit;")
            return New-X $name 'object'
        }
        ($ast -is [VariableExpressionAst]) {
            $n = $ast.VariablePath.UserPath
            if ($n -in '_', 'PSItem') { return New-X 'v' 'object' }
            if ($n -eq 'true')  { return New-X 'true' 'bool' }
            if ($n -eq 'false') { return New-X 'false' 'bool' }
            if ($n -eq 'null')  { return New-X 'null' 'object' }
            if ($ast.VariablePath.IsVariable -and $n -notmatch ':') {
                $i = $ctx.Vars.IndexOf($n)
                if ($i -lt 0) { $ctx.Vars.Add($n); $i = $ctx.Vars.Count - 1 }
                return New-X "K[$i]" 'object'
            }
            throw [FuseUnsupported]::new("variable `$$n")
        }
        ($ast -is [MemberExpressionAst] -and $ast -isnot [InvokeMemberExpressionAst]) {
            if ($ast.Static) { throw [FuseUnsupported]::new('static member') }
            if ($ast.Member -isnot [StringConstantExpressionAst]) { throw [FuseUnsupported]::new('dynamic member name') }
            $o = ConvertTo-FuseExpr $ast.Expression $ctx
            return New-X "R.Prop($(ConvertTo-FuseObject $o), $(Get-CsString $ast.Member.Value))" 'object'
        }
        ($ast -is [InvokeMemberExpressionAst]) {
            if ($ast.Static) { throw [FuseUnsupported]::new('static method') }
            if ($ast.Member -isnot [StringConstantExpressionAst]) { throw [FuseUnsupported]::new('dynamic method name') }
            $o = ConvertTo-FuseExpr $ast.Expression $ctx
            $n = Get-CsString $ast.Member.Value
            $argc = if ($ast.Arguments) { $ast.Arguments.Count } else { 0 }
            if ($argc -eq 0) { return New-X "R.M0($(ConvertTo-FuseObject $o), $n)" 'object' }
            if ($argc -eq 1) { $a = ConvertTo-FuseExpr $ast.Arguments[0] $ctx; return New-X "R.M1($(ConvertTo-FuseObject $o), $n, $(ConvertTo-FuseObject $a))" 'object' }
            throw [FuseUnsupported]::new('method arity')
        }
        ($ast -is [UnaryExpressionAst]) {
            $x = ConvertTo-FuseExpr $ast.Child $ctx
            switch ($ast.TokenKind.ToString()) {
                'Not'   { return New-X "!($(ConvertTo-FuseBool $x))" 'bool' }
                'Exclaim' { return New-X "!($(ConvertTo-FuseBool $x))" 'bool' }
                'Minus' { return New-X "R.Neg($(ConvertTo-FuseObject $x))" 'object' }
                default { throw [FuseUnsupported]::new("unary $($ast.TokenKind)") }
            }
        }
        ($ast -is [ArrayLiteralAst]) {
            $parts = foreach ($e in $ast.Elements) { ConvertTo-FuseObject (ConvertTo-FuseExpr $e $ctx) }
            return New-X "(object)new object[] { $($parts -join ', ') }" 'object'
        }
        ($ast -is [BinaryExpressionAst]) {
            $k = $ast.Operator.ToString()
            $l = ConvertTo-FuseExpr $ast.Left $ctx
            $r = ConvertTo-FuseExpr $ast.Right $ctx
            if ($k -eq 'And') { return New-X "($(ConvertTo-FuseBool $l) && $(ConvertTo-FuseBool $r))" 'bool' }
            if ($k -eq 'Or')  { return New-X "($(ConvertTo-FuseBool $l) || $(ConvertTo-FuseBool $r))" 'bool' }
            if ($script:BinOps.ContainsKey($k))   { return New-X "R.$($script:BinOps[$k])($(ConvertTo-FuseObject $l), $(ConvertTo-FuseObject $r))" 'bool' }
            if ($script:ArithOps.ContainsKey($k)) { return New-X "R.$($script:ArithOps[$k])($(ConvertTo-FuseObject $l), $(ConvertTo-FuseObject $r))" 'object' }
            throw [FuseUnsupported]::new("operator $k")
        }
        default { throw [FuseUnsupported]::new("expression $($ast.GetType().Name)") }
    }
}

function Get-BlockExpr($sbAst, $ctx) {
    if ($sbAst -isnot [ScriptBlockAst]) { throw [FuseUnsupported]::new('expected a scriptblock') }
    if ($sbAst.ParamBlock -or $sbAst.BeginBlock -or $sbAst.ProcessBlock -or $sbAst.DynamicParamBlock) { throw [FuseUnsupported]::new('scriptblock with param/begin/process') }
    $st = $sbAst.EndBlock.Statements
    if ($st.Count -ne 1) { throw [FuseUnsupported]::new('multi-statement scriptblock') }
    ConvertTo-FuseExpr $st[0] $ctx
}

$script:Aliases = @{
    'where-object'='Where'; '?'='Where'; 'where'='Where'
    'foreach-object'='ForEach'; '%'='ForEach'; 'foreach'='ForEach'
    'select-object'='Select'; 'select'='Select'
    'sort-object'='Sort'; 'sort'='Sort'
    'group-object'='Group'; 'group'='Group'
    'measure-object'='Measure'; 'measure'='Measure'
}
$script:SwitchParams = 'Descending', 'NoElement', 'Sum', 'Average', 'Maximum', 'Minimum'

function Read-CommandArgs([CommandAst]$cmd) {
    # -> @{ Named = @{ name = ast-or-$true }; Positional = @(asts) }
    $named = @{}; $pos = [System.Collections.Generic.List[object]]::new()
    $els = $cmd.CommandElements
    for ($i = 1; $i -lt $els.Count; $i++) {
        $e = $els[$i]
        if ($e -is [CommandParameterAst]) {
            if ($e.Argument -and $e.ParameterName -in $script:SwitchParams) { throw [FuseUnsupported]::new("-$($e.ParameterName) with an explicit value") }
            if ($e.Argument) { $named[$e.ParameterName] = $e.Argument }
            elseif ($i + 1 -lt $els.Count -and $els[$i + 1] -isnot [CommandParameterAst] -and $e.ParameterName -notin $script:SwitchParams) { $named[$e.ParameterName] = $els[++$i] }
            else { $named[$e.ParameterName] = $true }
        } else { $pos.Add($e) }
    }
    @{ Named = $named; Positional = $pos }
}

function Get-StringList($ast) {
    $items = if ($ast -is [ArrayLiteralAst]) { $ast.Elements } else { @($ast) }
    foreach ($i in $items) {
        if ($i -isnot [StringConstantExpressionAst] -or $i.Value -match '[\*\?\[]') { throw [FuseUnsupported]::new('property list must be plain names') }
        $i.Value
    }
}
function Get-IntConst($ast) {
    if ($ast -is [ConstantExpressionAst] -and $ast.Value -is [int]) { return [int]$ast.Value }
    throw [FuseUnsupported]::new('count must be an integer literal')
}

function ConvertTo-FusePlan([string]$Pipeline) {
    $tokens = $null; $errs = $null
    $ast = [Parser]::ParseInput($Pipeline, [ref]$tokens, [ref]$errs)
    if ($errs.Count) { throw [FuseUnsupported]::new("parse error: $($errs[0].Message)") }
    $st = $ast.EndBlock.Statements
    if ($ast.ParamBlock -or $st.Count -ne 1 -or $st[0] -isnot [PipelineAst]) { throw [FuseUnsupported]::new('not a single pipeline') }
    $stages = foreach ($el in $st[0].PipelineElements) {
        if ($el -isnot [CommandAst]) { throw [FuseUnsupported]::new('non-command pipeline element') }
        $nm = $el.GetCommandName()
        if (-not $nm -or -not $script:Aliases.ContainsKey($nm.ToLowerInvariant())) { throw [FuseUnsupported]::new("command '$nm'") }
        $a = Read-CommandArgs $el
        @{ Kind = $script:Aliases[$nm.ToLowerInvariant()]; Args = $a }
    }
    ,@($stages)
}

function ConvertTo-FuseSource([string]$Pipeline, [string]$ClassName) {
    $plan = ConvertTo-FusePlan $Pipeline
    $ctx = @{ Consts = [System.Collections.Generic.List[string]]::new(); Vars = [System.Collections.Generic.List[string]]::new() }
    $segments = [System.Collections.Generic.List[object]]::new()   # each: @{ Body=<stage lines>; Sort=<sort info or $null> }
    $cur = [System.Collections.Generic.List[string]]::new()
    $stageNo = 0
    $counters = [System.Collections.Generic.List[string]]::new()

    foreach ($s in $plan) {
        $stageNo++
        $a = $s.Args
        switch ($s.Kind) {
            'Where' {
                $blk = if ($a.Named.ContainsKey('FilterScript')) { $a.Named['FilterScript'] } elseif ($a.Positional.Count -eq 1) { $a.Positional[0] } else { throw [FuseUnsupported]::new('Where-Object form') }
                if ($a.Named.Count -gt 1 -or ($a.Named.Count -eq 1 -and -not $a.Named.ContainsKey('FilterScript'))) { throw [FuseUnsupported]::new('Where-Object parameters') }
                if ($blk -isnot [ScriptBlockExpressionAst]) { throw [FuseUnsupported]::new('Where-Object needs a scriptblock') }
                $x = Get-BlockExpr $blk.ScriptBlock $ctx
                $cur.Add("      if (!($(ConvertTo-FuseBool $x))) continue;")
            }
            'ForEach' {
                $blk = if ($a.Named.ContainsKey('Process')) { $a.Named['Process'] } elseif ($a.Positional.Count -eq 1) { $a.Positional[0] } else { throw [FuseUnsupported]::new('ForEach-Object form') }
                if ($a.Named.Count -gt 1 -or ($a.Named.Count -eq 1 -and -not $a.Named.ContainsKey('Process'))) { throw [FuseUnsupported]::new('ForEach-Object parameters') }
                if ($blk -isnot [ScriptBlockExpressionAst]) { throw [FuseUnsupported]::new('ForEach-Object needs a scriptblock') }
                $x = Get-BlockExpr $blk.ScriptBlock $ctx
                $xo = ConvertTo-FuseObject $x
                $cur.Add($(if ($xo -eq 'v') { "      R.NoEnum(v);" } else { "      v = $xo; R.NoEnum(v);" }))
            }
            'Select' {
                $known = 'First', 'Skip', 'Property', 'ExpandProperty'
                foreach ($k in $a.Named.Keys) { if ($k -notin $known) { throw [FuseUnsupported]::new("Select-Object -$k") } }
                $first = $null; $skip = 0; $props = $null; $expand = $null
                if ($a.Named.ContainsKey('First')) { $first = Get-IntConst $a.Named['First'] }
                if ($a.Named.ContainsKey('Skip'))  { $skip = Get-IntConst $a.Named['Skip'] }
                if ($a.Named.ContainsKey('Property')) { $props = @(Get-StringList $a.Named['Property']) }
                elseif ($a.Positional.Count -eq 1) { $props = @(Get-StringList $a.Positional[0]) }
                elseif ($a.Positional.Count -gt 1) { throw [FuseUnsupported]::new('Select-Object positional') }
                if ($a.Named.ContainsKey('ExpandProperty')) { $expand = @(Get-StringList $a.Named['ExpandProperty']); if ($expand.Count -ne 1 -or $props) { throw [FuseUnsupported]::new('ExpandProperty combination') } }
                if ($null -ne $first -and $first -lt 0) { throw [FuseUnsupported]::new('negative -First') }
                if ($skip -lt 0) { throw [FuseUnsupported]::new('negative -Skip') }
                if ($skip -gt 0) { $counters.Add("int sk$stageNo = 0;"); $cur.Add("      if (sk$stageNo < $skip) { sk$stageNo++; continue; }") }
                # A later stage can drop the item that set stop, so test the limit again on entry.
                if ($first -gt 0) { $cur.Add("      if (fc$stageNo >= $first) break;") }
                if ($props)  { $cur.Add("      v = R.SelectProps(v, new string[] { $(($props | ForEach-Object { Get-CsString $_ }) -join ', ') });") }
                if ($expand) { $cur.Add("      v = R.Expand(v, $(Get-CsString $expand[0])); R.NoEnum(v);") }
                if ($null -ne $first) {
                    if ($first -eq 0) { $cur.Insert(0, "      if (res != null) return res;") }  # nothing passes
                    else { $counters.Add("int fc$stageNo = 0;"); $cur.Add("      if (++fc$stageNo >= $first) stop = true;") }
                }
            }
            'Sort' {
                $known = 'Property', 'Descending'
                foreach ($k in $a.Named.Keys) { if ($k -notin $known) { throw [FuseUnsupported]::new("Sort-Object -$k") } }
                $props = @()
                if ($a.Named.ContainsKey('Property')) { $props = @(Get-StringList $a.Named['Property']) }
                elseif ($a.Positional.Count -eq 1) { $props = @(Get-StringList $a.Positional[0]) }
                elseif ($a.Positional.Count -gt 1) { throw [FuseUnsupported]::new('Sort-Object positional') }
                $desc = $a.Named.ContainsKey('Descending')
                $pl = ($props | ForEach-Object { Get-CsString $_ }) -join ', '
                $segments.Add(@{ Body = ($cur -join "`n"); Counters = @($counters); Barrier = "l = R.Sort(l, new string[] { $pl }, $($desc.ToString().ToLower()));" })
                $cur.Clear(); $counters.Clear()
            }
            'Group' {
                $known = 'Property', 'NoElement'
                foreach ($k in $a.Named.Keys) { if ($k -notin $known) { throw [FuseUnsupported]::new("Group-Object -$k") } }
                if ($a.Named.ContainsKey('Property')) { $props = @(Get-StringList $a.Named['Property']) }
                elseif ($a.Positional.Count -eq 1) { $props = @(Get-StringList $a.Positional[0]) }
                else { throw [FuseUnsupported]::new('Group-Object needs plain property names') }
                $ne = $a.Named.ContainsKey('NoElement')
                $pl = ($props | ForEach-Object { Get-CsString $_ }) -join ', '
                $segments.Add(@{ Body = ($cur -join "`n"); Counters = @($counters); Barrier = "l = R.Group(l, new string[] { $pl }, $($ne.ToString().ToLower()));" })
                $cur.Clear(); $counters.Clear()
            }
            'Measure' {
                $known = 'Property', 'Sum', 'Average', 'Maximum', 'Minimum'
                foreach ($k in $a.Named.Keys) { if ($k -notin $known) { throw [FuseUnsupported]::new("Measure-Object -$k") } }
                $prop = 'null'
                if ($a.Named.ContainsKey('Property')) { $pp = @(Get-StringList $a.Named['Property']) }
                elseif ($a.Positional.Count -eq 1) { $pp = @(Get-StringList $a.Positional[0]) }
                elseif ($a.Positional.Count -gt 1) { throw [FuseUnsupported]::new('Measure-Object positional') }
                else { $pp = @() }
                if ($pp.Count -gt 1) { throw [FuseUnsupported]::new('Measure-Object with several properties') }
                if ($pp.Count -eq 1) { $prop = Get-CsString $pp[0] }
                $fl = foreach ($f in 'Sum', 'Average', 'Maximum', 'Minimum') { $a.Named.ContainsKey($f).ToString().ToLower() }
                $segments.Add(@{ Body = ($cur -join "`n"); Counters = @($counters); Barrier = "l = R.Measure(l, $prop, $($fl -join ', '));" })
                $cur.Clear(); $counters.Clear()
            }
        }
    }
    $segments.Add(@{ Body = ($cur -join "`n"); Counters = @($counters); Barrier = $null })

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('using System; using System.Collections.Generic; using FuseRT;')
    [void]$sb.AppendLine('namespace FuseGen {')
    [void]$sb.AppendLine("public static class $ClassName {")
    foreach ($c in $ctx.Consts) { [void]$sb.AppendLine("  $c") }
    $i = 0
    foreach ($seg in $segments) {
        [void]$sb.AppendLine("  static List<object> S$i(IEnumerable<object> src, object[] K) {")
        [void]$sb.AppendLine('    var res = new List<object>(); bool stop = false;')
        foreach ($c in $seg.Counters) { [void]$sb.AppendLine("    $c") }
        [void]$sb.AppendLine('    foreach (var it in src) {')
        [void]$sb.AppendLine('      object v = it;')
        if ($seg.Body) { [void]$sb.AppendLine($seg.Body) }
        [void]$sb.AppendLine('      res.Add(v);')
        [void]$sb.AppendLine('      if (stop) break;')
        [void]$sb.AppendLine('    }')
        [void]$sb.AppendLine('    return res;')
        [void]$sb.AppendLine('  }')
        $i++
    }
    [void]$sb.AppendLine('  public static object[] Run(FuseRT.FuseInput input, object[] K) {')
    [void]$sb.AppendLine('    var l = S0((object[])input.Data, K);')
    for ($j = 0; $j -lt $segments.Count; $j++) {
        if ($segments[$j].Barrier) {
            [void]$sb.AppendLine("    $($segments[$j].Barrier)")
            [void]$sb.AppendLine("    l = S$($j + 1)(l, K);")
        }
    }
    [void]$sb.AppendLine('    return l.ToArray();')
    [void]$sb.AppendLine('  }')
    [void]$sb.AppendLine('}}')
    @{ Source = $sb.ToString(); Vars = @($ctx.Vars) }
}

function Get-FusedPlan([string]$Pipeline) {
    if ($PSVersionTable.PSVersion.Major -lt 7) { return @{ Type = $null; Reason = 'needs PowerShell 7' } }
    if ($script:Cache.ContainsKey($Pipeline)) { return $script:Cache[$Pipeline] }
    $entry = $null
    try {
        $hash = [System.BitConverter]::ToString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Pipeline))).Replace('-', '').Substring(0, 16)
        $cn = "G_$hash"
        $gen = ConvertTo-FuseSource $Pipeline $cn
        if (-not ("FuseGen.$cn" -as [type])) {
            # The shared runtime is compiled once per process (or loaded from its DLL on disk) and referenced here,
            # so each pipeline compiles only its own small loop.
            try {
                Initialize-FuseRuntime
                $refs = @($script:RuntimeAssembly.Location, [psobject].Assembly.Location)
                # On .NET (PowerShell 7) the compiler needs these facade assemblies named explicitly. On .NET Framework they are not separate assemblies.
                if ($PSVersionTable.PSEdition -eq 'Core') { $refs += 'System.Runtime', 'System.Collections' }
                $refs = @($refs | Where-Object { $_ })
                Add-Type -TypeDefinition $gen.Source -Language CSharp -ReferencedAssemblies $refs -ErrorAction Stop
            } catch {
                # Fallback: the previous method, a copy of the runtime helpers inside each generated assembly.
                $rtSrc = ($script:RuntimeCs -split "`n" | Where-Object { $_ -notmatch '^using ' }) -join "`n"
                $rtSrc = $rtSrc.Replace('namespace FuseRT', "namespace FuseRT_$hash")
                $usings = 'using System; using System.Collections; using System.Collections.Generic; using System.Collections.Concurrent; using System.Globalization; using System.Linq; using System.Linq.Expressions; using System.Management.Automation; using System.Text.RegularExpressions;'
                $body = ($gen.Source -split "`n" | Select-Object -Skip 1) -join "`n"   # drop the original using line
                $body = $body.Replace('FuseRT.FuseInput', "FuseRT_$hash.FuseInput")   # Run names FuseRT.FuseInput; point it at the embedded copy
                $src = "$usings using FuseRT_$hash;`n" + $body + "`n" + $rtSrc
                $gen.Source = $src
                Add-Type -TypeDefinition $src -Language CSharp -ErrorAction Stop
            }
        }
        $entry = @{ Type = [type]"FuseGen.$cn"; Vars = $gen.Vars; Source = $gen.Source; Reason = $null; Input = $null }
    } catch {
        $m = $_.Exception.Message
        if ($_.Exception -is [FuseUnsupported]) { $m = "unsupported: $m" } else { $m = "compile failed: $m" }
        $entry = @{ Type = $null; Vars = @(); Source = $null; Reason = $m }
    }
    $script:Cache[$Pipeline] = $entry
    $entry
}

function Invoke-Stock([string]$psfusePipeline, $psfuseInput, [hashtable]$psfuseVars) {
    # Every name here has the psfuse prefix: a plain local would hide or overwrite a variable of the caller with the same name.
    $psfuseBlock = [scriptblock]::Create('$input | ' + $psfusePipeline)
    foreach ($psfuseName in @($psfuseVars.Keys)) { Set-Variable -Name $psfuseName -Value $psfuseVars[$psfuseName] }
    $psfuseInput | & $psfuseBlock
}

function Get-FusePipelineVariable([string]$Pipeline) {
    $tokens = $null; $errors = $null
    $ast = [Parser]::ParseInput($Pipeline, [ref]$tokens, [ref]$errors)
    $skip = @('_', 'PSItem', 'input', 'true', 'false', 'null', 'this', 'args', 'PSCmdlet', 'MyInvocation')
    $ast.FindAll({ param($node) $node -is [VariableExpressionAst] }, $true) |
        ForEach-Object { $_.VariablePath.UserPath } |
        Where-Object { $_ -notin $skip -and $_ -notmatch ':' } |
        Select-Object -Unique
}

function Invoke-Fused {
    <#
      Invoke-Fused -InputObject $data -Pipeline 'Where-Object { $_.Age -gt $min } | ForEach-Object { $_.Name }' -Variables @{ min = 30 }
      Variables not given in -Variables are looked up in the caller's scope.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowNull()]$InputObject,
        [Parameter(Mandatory)][string]$Pipeline,
        [hashtable]$Variables = @{},
        [switch]$ForceStock
    )
    $plan = if ($ForceStock) { @{ Type = $null; Reason = 'forced stock' } } else { Get-FusedPlan $Pipeline }
    $resolved = @{}
    if ($plan.Type) {
        try {
            $k = [object[]]::new($plan.Vars.Count)
            for ($i = 0; $i -lt $k.Length; $i++) {
                $n = $plan.Vars[$i]
                if ($Variables.ContainsKey($n)) { $k[$i] = $Variables[$n] }
                else { $k[$i] = Get-Variable -Name $n -Scope 1 -ValueOnly -ErrorAction Stop }
                $resolved[$n] = $k[$i]
            }
            # direct assignment (not via an if-expression) so an existing object[] is passed without a copy
            if ($InputObject -is [object[]]) { $src = $InputObject } else { [object[]]$src = @($InputObject) }
            $fuseInput = $plan.Input
            if (-not $fuseInput) {
                # Take the holder type from Run's own signature: the shared FuseRT.FuseInput, or the embedded copy (FuseRT_<hash>.FuseInput) in the fallback.
                $fuseInput = [Activator]::CreateInstance($plan.Type.GetMethod('Run').GetParameters()[0].ParameterType)
                $plan.Input = $fuseInput
            }
            $fuseInput.Data = $src
            try { $res = $plan.Type::Run($fuseInput, $k) } finally { $fuseInput.Data = $null }
            Write-Verbose 'fused: compiled loop'
            return $res
        } catch {
            Write-Verbose "fused run failed ($(if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message })); re-running on stock engine"
        }
    } else { Write-Verbose "stock engine ($($plan.Reason))" }
    # stock path (needs caller variables visible: copy them in)
    # A local of this function hides a variable of the caller with the same name, so copy the variables of the pipeline from the caller scope.
    $vars = @{}
    foreach ($n2 in (Get-FusePipelineVariable $Pipeline)) {
        if ($resolved.ContainsKey($n2)) { $vars[$n2] = $resolved[$n2] }
        else {
            $found = Get-Variable -Name $n2 -Scope 1 -ErrorAction SilentlyContinue
            if ($found) { $vars[$n2] = $found.Value }
        }
    }
    foreach ($k2 in $Variables.Keys) { $vars[$k2] = $Variables[$k2] }
    Invoke-Stock $Pipeline $InputObject $vars
}

function Get-FusedSource([string]$Pipeline) {
    $p = Get-FusedPlan $Pipeline
    if ($p.Source) { $p.Source } else { "// not fused: $($p.Reason)" }
}
