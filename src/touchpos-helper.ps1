# Touch POS helper: keeps the data in a SQLite database and downloads customer pictures.
# Started hidden by Start-TouchPOS.cmd. It listens on 127.0.0.1 only and needs the key from helper.key.
# Uses winsqlite3.dll, the SQLite engine built into Windows 10 and 11, so nothing extra is installed.
# It opens the Touch POS window itself once the database is ready (settings come from TP_* variables).
$ErrorActionPreference = 'Stop'
$port = 47615
if ($env:TP_PORT) { $port = [int]$env:TP_PORT }  # only for testing; the app always uses 47615
$helperVersion = '2.0.0'

$dataDir = $env:TP_DATA
if (-not $dataDir) { $dataDir = Join-Path $env:ProgramData 'TouchPOS' }
New-Item -ItemType Directory -Force -Path $dataDir | Out-Null
$keyFile = Join-Path $dataDir 'helper.key'
if (-not (Test-Path -LiteralPath $keyFile)) { [IO.File]::WriteAllText($keyFile, [guid]::NewGuid().ToString('N')) }
$key = ([IO.File]::ReadAllText($keyFile)).Trim()
$logFile = Join-Path $dataDir 'helper.log'
function Write-Log($text) { try { Add-Content -LiteralPath $logFile -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $text) } catch { } }

function Open-Window($withKey) {
  if (-not $env:TP_BR) { return }
  $url = $env:TP_URL
  if ($withKey) { $url = $url + '?k=' + $key }
  $url = $url + $env:TP_HASH
  Start-Process -FilePath $env:TP_BR -ArgumentList ('--app="' + $url + '" ' + $env:TP_ARGS)
}

# Is a helper already running? Then just open the window.
$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $port)
try { $listener.Start() } catch {
  Open-Window $true
  exit 0
}

try {
  Add-Type -AssemblyName System.Web
  Add-Type -AssemblyName System.Web.Extensions
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WinSqlite {
  const string D = "winsqlite3.dll";
  [DllImport(D, CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Unicode)] public static extern int sqlite3_open16(string file, out IntPtr db);
  [DllImport(D, CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Unicode)] public static extern int sqlite3_prepare16_v2(IntPtr db, string sql, int bytes, out IntPtr stmt, IntPtr tail);
  [DllImport(D, CallingConvention = CallingConvention.StdCall, CharSet = CharSet.Unicode)] public static extern int sqlite3_bind_text16(IntPtr stmt, int index, string value, int bytes, IntPtr destructor);
  [DllImport(D, CallingConvention = CallingConvention.StdCall)] public static extern int sqlite3_bind_blob(IntPtr stmt, int index, byte[] value, int bytes, IntPtr destructor);
  [DllImport(D, CallingConvention = CallingConvention.StdCall)] public static extern int sqlite3_bind_int64(IntPtr stmt, int index, long value);
  [DllImport(D, CallingConvention = CallingConvention.StdCall)] public static extern int sqlite3_bind_null(IntPtr stmt, int index);
  [DllImport(D, CallingConvention = CallingConvention.StdCall)] public static extern int sqlite3_step(IntPtr stmt);
  [DllImport(D, CallingConvention = CallingConvention.StdCall)] public static extern int sqlite3_finalize(IntPtr stmt);
  [DllImport(D, CallingConvention = CallingConvention.StdCall)] public static extern int sqlite3_column_count(IntPtr stmt);
  [DllImport(D, CallingConvention = CallingConvention.StdCall)] public static extern int sqlite3_column_type(IntPtr stmt, int col);
  [DllImport(D, CallingConvention = CallingConvention.StdCall)] public static extern IntPtr sqlite3_column_text16(IntPtr stmt, int col);
  [DllImport(D, CallingConvention = CallingConvention.StdCall)] public static extern IntPtr sqlite3_column_blob(IntPtr stmt, int col);
  [DllImport(D, CallingConvention = CallingConvention.StdCall)] public static extern int sqlite3_column_bytes(IntPtr stmt, int col);
  [DllImport(D, CallingConvention = CallingConvention.StdCall)] public static extern long sqlite3_column_int64(IntPtr stmt, int col);
  [DllImport(D, CallingConvention = CallingConvention.StdCall)] public static extern IntPtr sqlite3_errmsg16(IntPtr db);
}
'@
  # NFC readers (PC/SC, through winscard.dll, built into Windows). A background thread keeps the
  # chosen reader listening all the time, reads each tag's UID once per tap, and reconnects by itself.
  Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
public static class NfcWatch {
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  struct RS { public string reader; public IntPtr user; public uint cur; public uint ev; public uint atrLen; [MarshalAs(UnmanagedType.ByValArray, SizeConst = 36)] public byte[] atr; }
  [DllImport("winscard.dll")] static extern int SCardEstablishContext(uint scope, IntPtr r1, IntPtr r2, out IntPtr ctx);
  [DllImport("winscard.dll")] static extern int SCardReleaseContext(IntPtr ctx);
  [DllImport("winscard.dll", CharSet = CharSet.Unicode, EntryPoint = "SCardListReadersW")] static extern int SCardListReaders(IntPtr ctx, string groups, char[] readers, ref int len);
  [DllImport("winscard.dll", CharSet = CharSet.Unicode, EntryPoint = "SCardGetStatusChangeW")] static extern int SCardGetStatusChange(IntPtr ctx, int timeout, [In, Out] RS[] states, int count);
  [DllImport("winscard.dll", CharSet = CharSet.Unicode, EntryPoint = "SCardConnectW")] static extern int SCardConnect(IntPtr ctx, string reader, uint share, uint protocols, out IntPtr card, out uint proto);
  [DllImport("winscard.dll")] static extern int SCardDisconnect(IntPtr card, uint disp);
  [DllImport("winscard.dll")] static extern int SCardTransmit(IntPtr card, IntPtr sendPci, byte[] send, int sendLen, IntPtr recvPci, byte[] recv, ref int recvLen);

  public class Tap { public long Seq; public string Uid; public string Reader; public string Error; public long At; }
  static readonly object L = new object();
  static readonly List<Tap> taps = new List<Tap>();
  static long seq = 0;
  public static volatile string Selected = "";
  public static volatile string Active = "";
  public static volatile string State = "Starting";
  public static string[] Readers = new string[0];
  static Thread th;
  static string lastUid = ""; static long lastAt = 0;

  static long Now() { return (long)(DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalMilliseconds; }
  public static void Start() { if (th != null) return; th = new Thread(Run); th.IsBackground = true; th.Start(); }
  public static long LastSeq { get { lock (L) { return seq; } } }
  public static Tap[] Since(long s) { lock (L) { return taps.FindAll(delegate(Tap t) { return t.Seq > s; }).ToArray(); } }
  static void Add(string uid, string reader, string err) {
    lock (L) {
      long n = Now();
      if (uid != null && uid == lastUid && n - lastAt < 1500) return;  // the same tag read twice by accident
      if (uid != null) { lastUid = uid; lastAt = n; }
      seq++; taps.Add(new Tap { Seq = seq, Uid = uid, Reader = reader, Error = err, At = n });
      if (taps.Count > 50) taps.RemoveAt(0);
    }
  }
  static string[] List(IntPtr ctx) {
    int len = 0; int rc = SCardListReaders(ctx, null, null, ref len);
    if (rc == unchecked((int)0x8010002E) || len == 0) return new string[0];
    if (rc != 0) throw new Exception("Cannot list readers (0x" + rc.ToString("X8") + ")");
    char[] b = new char[len]; rc = SCardListReaders(ctx, null, b, ref len);
    if (rc == unchecked((int)0x8010002E)) return new string[0];
    if (rc != 0) throw new Exception("Cannot list readers (0x" + rc.ToString("X8") + ")");
    List<string> o = new List<string>();
    foreach (string s in new string(b, 0, len).Split('\0')) if (s.Length > 0) o.Add(s);
    return o.ToArray();
  }
  static void ReadUid(IntPtr ctx, string reader) {
    IntPtr card; uint proto;
    int rc = SCardConnect(ctx, reader, 2, 3, out card, out proto);
    if (rc != 0) { Add(null, reader, "The tag could not be read. Tap it again."); return; }
    IntPtr pci = Marshal.AllocHGlobal(8);
    try {
      Marshal.WriteInt32(pci, 0, (int)proto); Marshal.WriteInt32(pci, 4, 8);
      byte[] cmd = new byte[] { 0xFF, 0xCA, 0x00, 0x00, 0x00 };
      byte[] r = new byte[258]; int rl = r.Length;
      rc = SCardTransmit(card, pci, cmd, cmd.Length, IntPtr.Zero, r, ref rl);
      if (rc == 0 && rl > 2 && r[rl - 2] == 0x90 && r[rl - 1] == 0x00) {
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < rl - 2; i++) sb.Append(r[i].ToString("X2"));
        Add(sb.ToString(), reader, null);
      } else Add(null, reader, "The tag did not give an ID. Tap it again.");
    } finally { Marshal.FreeHGlobal(pci); SCardDisconnect(card, 0); }
  }
  static void Run() {
    IntPtr ctx = IntPtr.Zero; uint last = 0; bool present = false; string watching = "";
    while (true) {
      try {
        if (ctx == IntPtr.Zero) { int rc0 = SCardEstablishContext(0, IntPtr.Zero, IntPtr.Zero, out ctx); if (rc0 != 0) { ctx = IntPtr.Zero; Readers = new string[0]; Active = ""; State = "No NFC reader connected"; Thread.Sleep(1500); continue; } }
        string[] rs = List(ctx); Readers = rs;
        if (rs.Length == 0) { Active = ""; State = "No NFC reader connected"; watching = ""; Thread.Sleep(1000); continue; }
        string want = Selected, r = rs[0];
        foreach (string x in rs) if (x == want) r = x;
        if (r != watching) { watching = r; last = 0; present = false; }
        Active = r;
        RS[] st = new RS[] { new RS { reader = r, cur = last, atr = new byte[36] } };
        int rc = SCardGetStatusChange(ctx, 700, st, 1);
        if (rc == unchecked((int)0x8010000A)) { State = "Listening"; continue; }
        if (rc != 0) throw new Exception("Reader stopped (0x" + rc.ToString("X8") + ")");
        last = st[0].ev & ~2u;
        bool now = (st[0].ev & 0x20) != 0;
        if (now && !present) ReadUid(ctx, r);
        present = now; State = "Listening";
      } catch (Exception e) {
        State = "Reconnecting: " + e.Message; watching = "";
        if (ctx != IntPtr.Zero) { try { SCardReleaseContext(ctx); } catch { } ctx = IntPtr.Zero; }
        Thread.Sleep(1000);
      }
    }
  }
}
'@
  # Email sending on its own thread, so a slow mail service never holds up the till.
  # 2.0.0: sends through Resend (HTTPS API) or the shop's own SMTP server.
  Add-Type -AssemblyName System.Security
  Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Mail;
using System.Text;
using System.Threading;
public static class Mailer {
  public class Job { public long Id; public string Provider = "smtp"; public string ApiKey = ""; public string ReplyTo = ""; public string Host = ""; public int Port = 587; public bool Ssl = true; public string User = ""; public string Pass = ""; public string From = ""; public string FromName = ""; public string To = ""; public string Subject = ""; public string Text = ""; public string Html = ""; public string Batch = ""; public List<string> AttNames = new List<string>(); public List<byte[]> AttData = new List<byte[]>(); public string State = "queued"; public string Error = ""; public long Done; }
  static readonly object L = new object();
  static readonly Queue<Job> q = new Queue<Job>();
  static readonly Dictionary<long, Job> all = new Dictionary<long, Job>();
  static long n = 0; static Thread th;
  public static long Add(Job j) {
    lock (L) {
      n++; j.Id = n; all[j.Id] = j; q.Enqueue(j);
      if (all.Count > 5000) { List<long> old = new List<long>(); foreach (long k in all.Keys) if (k < n - 4000) old.Add(k); foreach (long k in old) all.Remove(k); }
      if (th == null) { th = new Thread(Run); th.IsBackground = true; th.Start(); }
      Monitor.Pulse(L);
    }
    return j.Id;
  }
  public static Job Get(long id) { lock (L) { Job j; return all.TryGetValue(id, out j) ? j : null; } }
  static string Js(string s) {
    if (s == null) return "\"\"";
    StringBuilder b = new StringBuilder("\"");
    foreach (char c in s) {
      switch (c) { case '"': b.Append("\\\""); break; case '\\': b.Append("\\\\"); break; case '\n': b.Append("\\n"); break; case '\r': b.Append("\\r"); break; case '\t': b.Append("\\t"); break;
        default: if (c < 32 || c == '<' || c == '>' || c == '&' || c > 126) b.Append("\\u" + ((int)c).ToString("x4")); else b.Append(c); break; }
    }
    return b.Append('"').ToString();
  }
  static void SendResend(Job j) {
    StringBuilder b = new StringBuilder("{");
    b.Append("\"from\":" + Js(j.FromName.Length > 0 ? j.FromName.Replace("\"", "") + " <" + j.From + ">" : j.From));
    b.Append(",\"to\":[" + Js(j.To) + "],\"subject\":" + Js(j.Subject) + ",\"text\":" + Js(j.Text));
    if (j.Html.Length > 0) b.Append(",\"html\":" + Js(j.Html));
    if (j.ReplyTo.Length > 0) b.Append(",\"reply_to\":" + Js(j.ReplyTo));
    if (j.AttNames.Count > 0) {
      b.Append(",\"attachments\":[");
      for (int i = 0; i < j.AttNames.Count; i++) { if (i > 0) b.Append(','); b.Append("{\"filename\":" + Js(j.AttNames[i]) + ",\"content\":\"" + Convert.ToBase64String(j.AttData[i]) + "\"}"); }
      b.Append(']');
    }
    b.Append('}');
    byte[] body = Encoding.UTF8.GetBytes(b.ToString());
    for (int attempt = 1; ; attempt++) {
      HttpWebRequest r = (HttpWebRequest)WebRequest.Create("https://api.resend.com/emails");
      r.Method = "POST"; r.ContentType = "application/json"; r.Timeout = 30000; r.UserAgent = "TouchPOS";
      r.Headers["Authorization"] = "Bearer " + j.ApiKey;
      using (Stream s = r.GetRequestStream()) s.Write(body, 0, body.Length);
      try { using (HttpWebResponse x = (HttpWebResponse)r.GetResponse()) { } return; }
      catch (WebException e) {
        HttpWebResponse x = e.Response as HttpWebResponse;
        if (x == null) throw;
        string msg; using (StreamReader rd = new StreamReader(x.GetResponseStream())) msg = rd.ReadToEnd();
        int code = (int)x.StatusCode;
        if (code == 429 && attempt < 4) { Thread.Sleep(1500 * attempt); continue; }
        int i = msg.IndexOf("\"message\":\"");
        if (i >= 0) { int k = msg.IndexOf('"', i + 11); if (k > i) msg = msg.Substring(i + 11, k - i - 11); }
        throw new Exception("Resend " + code + ": " + msg);
      }
    }
  }
  static void SendSmtp(Job j) {
    using (MailMessage m = new MailMessage()) {
      m.From = new MailAddress(j.From, j.FromName);
      m.To.Add(j.To);
      if (j.ReplyTo.Length > 0) m.ReplyToList.Add(j.ReplyTo);
      m.Subject = j.Subject;
      m.Body = j.Text;
      if (j.Html.Length > 0) m.AlternateViews.Add(AlternateView.CreateAlternateViewFromString(j.Html, null, "text/html"));
      for (int i = 0; i < j.AttNames.Count; i++) m.Attachments.Add(new Attachment(new MemoryStream(j.AttData[i]), j.AttNames[i], "application/pdf"));
      using (SmtpClient c = new SmtpClient(j.Host, j.Port)) {
        c.EnableSsl = j.Ssl; c.Timeout = 30000;
        if (j.User.Length > 0) c.Credentials = new NetworkCredential(j.User, j.Pass);
        c.Send(m);
      }
    }
  }
  static void Run() {
    try { ServicePointManager.SecurityProtocol |= (SecurityProtocolType)3072; } catch { }
    while (true) {
      Job j;
      lock (L) { while (q.Count == 0) Monitor.Wait(L); j = q.Dequeue(); j.State = "sending"; }
      try {
        if (j.Provider == "resend") SendResend(j); else SendSmtp(j);
        j.State = "sent";
      } catch (Exception e) {
        Exception x = e; while (x.InnerException != null) x = x.InnerException;
        j.State = "failed"; j.Error = e.Message + (x != e ? " (" + x.Message + ")" : "");
      }
      j.Pass = ""; j.ApiKey = ""; j.AttData.Clear(); j.Done = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalMilliseconds;
      if (j.Batch.Length > 0) Thread.Sleep(j.Provider == "resend" ? 600 : 1200);  // bulk mail goes out gently
    }
  }
}
'@
  # 2.0.0: one customer display window only. Finds it by its title, puts it on the chosen monitor and closes extras.
  Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class WinWin {
  delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int c);
  [DllImport("user32.dll")] static extern bool MoveWindow(IntPtr h, int x, int y, int w, int hh, bool r);
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr h);
  [DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  public static List<IntPtr> Find(string prefix) {
    List<IntPtr> o = new List<IntPtr>();
    EnumWindows(delegate (IntPtr h, IntPtr l) {
      if (!IsWindowVisible(h)) return true;
      StringBuilder s = new StringBuilder(256); GetWindowText(h, s, 256);
      if (s.ToString().StartsWith(prefix, StringComparison.Ordinal)) o.Add(h);
      return true;
    }, IntPtr.Zero);
    return o;
  }
  public static int Place(string prefix, int x, int y, int w, int h) {
    List<IntPtr> l = Find(prefix);
    for (int i = 1; i < l.Count; i++) PostMessage(l[i], 0x0010, IntPtr.Zero, IntPtr.Zero);
    if (l.Count == 0) return 0;
    ShowWindow(l[0], 9);
    if (w > 0 && h > 0) MoveWindow(l[0], x, y, w, h, true);
    BringWindowToTop(l[0]); SetForegroundWindow(l[0]);
    return l.Count;
  }
}
'@
  # 2.0.0: file encryption. AES-256 (CBC) with an HMAC-SHA256 seal over the whole file (encrypt-then-MAC),
  # keys from a password with PBKDF2-SHA256. AES-GCM is not available in Windows PowerShell 5.1 (.NET Framework).
  Add-Type -TypeDefinition @'
using System;
using System.Security.Cryptography;
using System.Text;
public static class Vault {
  static readonly byte[] Magic = Encoding.ASCII.GetBytes("TPENC1");
  static byte[] Sub(byte[] k, string s) { using (HMACSHA256 h = new HMACSHA256(k)) return h.ComputeHash(Encoding.UTF8.GetBytes(s)); }
  public static byte[] Derive(string pw, byte[] salt, int iters) { using (Rfc2898DeriveBytes d = new Rfc2898DeriveBytes(pw, salt, iters, HashAlgorithmName.SHA256)) return d.GetBytes(32); }
  public static byte[] Random(int n) { byte[] b = new byte[n]; using (RandomNumberGenerator r = RandomNumberGenerator.Create()) r.GetBytes(b); return b; }
  public static bool IsEnc(byte[] b) { if (b == null || b.Length < 6 + 16 + 16 + 32) return false; for (int i = 0; i < 6; i++) if (b[i] != Magic[i]) return false; return true; }
  public static byte[] Enc(byte[] data, byte[] key) {
    byte[] ct, iv;
    using (Aes a = Aes.Create()) {
      a.KeySize = 256; a.Key = Sub(key, "enc"); a.Mode = CipherMode.CBC; a.Padding = PaddingMode.PKCS7; a.GenerateIV(); iv = a.IV;
      using (ICryptoTransform t = a.CreateEncryptor()) ct = t.TransformFinalBlock(data, 0, data.Length);
    }
    byte[] o = new byte[6 + 16 + ct.Length + 32];
    Buffer.BlockCopy(Magic, 0, o, 0, 6); Buffer.BlockCopy(iv, 0, o, 6, 16); Buffer.BlockCopy(ct, 0, o, 22, ct.Length);
    byte[] mac; using (HMACSHA256 h = new HMACSHA256(Sub(key, "mac"))) mac = h.ComputeHash(o, 0, 22 + ct.Length);
    Buffer.BlockCopy(mac, 0, o, 22 + ct.Length, 32);
    return o;
  }
  public static byte[] Dec(byte[] b, byte[] key) {
    if (!IsEnc(b)) throw new Exception("Not an encrypted Touch POS file");
    int n = b.Length - 22 - 32;
    byte[] mac; using (HMACSHA256 h = new HMACSHA256(Sub(key, "mac"))) mac = h.ComputeHash(b, 0, 22 + n);
    int diff = 0; for (int i = 0; i < 32; i++) diff |= mac[i] ^ b[22 + n + i];
    if (diff != 0) throw new Exception("Wrong password, or the file was changed");
    byte[] iv = new byte[16]; Buffer.BlockCopy(b, 6, iv, 0, 16);
    using (Aes a = Aes.Create()) {
      a.KeySize = 256; a.Key = Sub(key, "enc"); a.IV = iv; a.Mode = CipherMode.CBC; a.Padding = PaddingMode.PKCS7;
      using (ICryptoTransform t = a.CreateDecryptor()) return t.TransformFinalBlock(b, 22, n);
    }
  }
}
'@

  try { [NfcWatch]::Start() } catch { Write-Log ('NFC reader support could not start: ' + $_.Exception.Message) }


  $script:db = [IntPtr]::Zero
  $dbFile = Join-Path $dataDir 'touchpos.db'
  if ([WinSqlite]::sqlite3_open16($dbFile, [ref]$script:db) -ne 0) { throw ('Cannot open the database ' + $dbFile) }
  $TRANSIENT = [IntPtr](-1)

  function Invoke-Sql([string]$sql, [object[]]$params) {
    # Runs one statement. Returns rows as arrays (text as strings, blobs as byte arrays, integers as Int64).
    $st = [IntPtr]::Zero
    if ([WinSqlite]::sqlite3_prepare16_v2($script:db, $sql, -1, [ref]$st, [IntPtr]::Zero) -ne 0) {
      throw ('SQL error: ' + [Runtime.InteropServices.Marshal]::PtrToStringUni([WinSqlite]::sqlite3_errmsg16($script:db)))
    }
    try {
      $i = 1
      foreach ($p in $params) {
        if ($null -eq $p) { [void][WinSqlite]::sqlite3_bind_null($st, $i) }
        elseif ($p -is [byte[]]) { [void][WinSqlite]::sqlite3_bind_blob($st, $i, $p, $p.Length, $TRANSIENT) }
        elseif ($p -is [int] -or $p -is [long]) { [void][WinSqlite]::sqlite3_bind_int64($st, $i, [long]$p) }
        else { [void][WinSqlite]::sqlite3_bind_text16($st, $i, [string]$p, -1, $TRANSIENT) }
        $i++
      }
      $rows = New-Object System.Collections.ArrayList
      while ($true) {
        $rc = [WinSqlite]::sqlite3_step($st)
        if ($rc -eq 101) { break }
        if ($rc -ne 100) { throw ('SQL error: ' + [Runtime.InteropServices.Marshal]::PtrToStringUni([WinSqlite]::sqlite3_errmsg16($script:db))) }
        $n = [WinSqlite]::sqlite3_column_count($st)
        $row = New-Object object[] $n
        for ($c = 0; $c -lt $n; $c++) {
          switch ([WinSqlite]::sqlite3_column_type($st, $c)) {
            1 { $row[$c] = [WinSqlite]::sqlite3_column_int64($st, $c) }
            3 { $row[$c] = [Runtime.InteropServices.Marshal]::PtrToStringUni([WinSqlite]::sqlite3_column_text16($st, $c)) }
            4 {
              $len = [WinSqlite]::sqlite3_column_bytes($st, $c)
              $bytes = New-Object byte[] $len
              if ($len -gt 0) { [Runtime.InteropServices.Marshal]::Copy([WinSqlite]::sqlite3_column_blob($st, $c), $bytes, 0, $len) }
              $row[$c] = $bytes
            }
            default { $row[$c] = $null }
          }
        }
        [void]$rows.Add($row)
      }
      return , $rows
    } finally { [void][WinSqlite]::sqlite3_finalize($st) }
  }

  [void](Invoke-Sql 'PRAGMA busy_timeout=5000' @())
  [void](Invoke-Sql 'PRAGMA journal_mode=WAL' @())
  [void](Invoke-Sql 'CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT NOT NULL)' @())
  [void](Invoke-Sql 'CREATE TABLE IF NOT EXISTS customers (id TEXT PRIMARY KEY, pos INTEGER, name TEXT, email TEXT, phone TEXT, photo_url TEXT, photo BLOB, photo_type TEXT, data TEXT NOT NULL, updated INTEGER)' @())
  [void](Invoke-Sql 'CREATE INDEX IF NOT EXISTS customers_name ON customers(name)' @())
  [void](Invoke-Sql 'CREATE INDEX IF NOT EXISTS customers_email ON customers(email)' @())
  # 1.6.0: NFC tag UID linked to the customer, with who linked it and when
  $cols = @(foreach ($x in (Invoke-Sql 'PRAGMA table_info(customers)' @())) { [string]$x[1] })
  if ($cols -notcontains 'nfc_uid') {
    [void](Invoke-Sql 'ALTER TABLE customers ADD COLUMN nfc_uid TEXT' @())
    [void](Invoke-Sql 'ALTER TABLE customers ADD COLUMN nfc_by TEXT' @())
    [void](Invoke-Sql 'ALTER TABLE customers ADD COLUMN nfc_at INTEGER' @())
  }
  [void](Invoke-Sql 'CREATE INDEX IF NOT EXISTS customers_nfc ON customers(nfc_uid)' @())
  # 1.7.0: audit log (add and read only; each entry is chained to the one before by a hash)
  [void](Invoke-Sql 'CREATE TABLE IF NOT EXISTS audit (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER, user_id TEXT, user_name TEXT, role TEXT, method TEXT, auth_by TEXT, category TEXT, action TEXT, target TEXT, summary TEXT, detail TEXT, prev TEXT, hash TEXT)' @())
  [void](Invoke-Sql 'CREATE INDEX IF NOT EXISTS audit_at ON audit(at)' @())
  # 2.0.0: scheduled emails and customer visits
  [void](Invoke-Sql 'CREATE TABLE IF NOT EXISTS mail_jobs (id INTEGER PRIMARY KEY AUTOINCREMENT, created INTEGER, created_by TEXT, due INTEGER, status TEXT, subject TEXT, body TEXT, closure_key TEXT, sent INTEGER, failed INTEGER, info TEXT)' @())
  [void](Invoke-Sql 'UPDATE mail_jobs SET status = ?, info = ? WHERE status = ?' @('interrupted', 'Touch POS closed while this email was sending. Some customers may not have it.', 'sending'))
  [void](Invoke-Sql 'CREATE TABLE IF NOT EXISTS visits (at INTEGER, cid TEXT, via TEXT)' @())
  [void](Invoke-Sql 'CREATE INDEX IF NOT EXISTS visits_at ON visits(at)' @())
  $script:ready = $true
  Write-Log ('Helper ' + $helperVersion + ' started, database ' + $dbFile)
} catch {
  Write-Log ('Helper could not start: ' + $_.Exception.Message)
  $listener.Stop()
  Open-Window $false
  exit 1
}

$json = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$json.MaxJsonLength = [int]::MaxValue
$json.RecursionLimit = 1000
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
$utf8 = New-Object System.Text.UTF8Encoding($false)
$allowedKeys = @('p', 'c', 's', 't', 'y', 'v', 'u', 'l')

function Get-Customers {
  $rows = Invoke-Sql 'SELECT data, photo, photo_type FROM customers ORDER BY pos, rowid' @()
  if ($rows.Count -eq 0) { return $null }
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.Append('[')
  $first = $true
  foreach ($r in $rows) {
    if (-not $first) { [void]$sb.Append(',') }
    $first = $false
    $photo = ''
    if ($r[1] -is [byte[]] -and $r[1].Length -gt 0) {
      $type = $r[2]; if (-not $type) { $type = 'image/jpeg' }
      $photo = 'data:' + $type + ';base64,' + [Convert]::ToBase64String($r[1])
    }
    [void]$sb.Append('{"photo":"').Append($photo).Append('"')
    $data = [string]$r[0]
    if ($data.Length -gt 2) { [void]$sb.Append(',').Append($data.Substring(1)) } else { [void]$sb.Append('}') }
  }
  [void]$sb.Append(']')
  return $sb.ToString()
}

function Set-Customers([string]$text) {
  $list = $json.DeserializeObject($text)
  if ($null -eq $list) { $list = @() }
  $now = [long]([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalMilliseconds
  [void](Invoke-Sql 'BEGIN' @())
  try {
    [void](Invoke-Sql 'CREATE TEMP TABLE IF NOT EXISTS keep_ids (id TEXT PRIMARY KEY)' @())
    [void](Invoke-Sql 'DELETE FROM keep_ids' @())
    $pos = 0
    foreach ($c in $list) {
      if (-not ($c -is [System.Collections.Generic.Dictionary[string, object]])) { continue }
      $id = [string]$c['id']
      if (-not $id) { continue }
      $photo = $null
      if ($c.ContainsKey('photo')) { $photo = $c['photo']; [void]$c.Remove('photo') }
      $name = [string]$c['name']; $email = [string]$c['email']; $phone = [string]$c['phone']; $purl = [string]$c['photoUrl']
      $nu = $null; $nb = $null; $na = $null
      $nf = $c['nfc']
      if ($nf -is [System.Collections.Generic.Dictionary[string, object]] -and $nf['uid']) { $nu = [string]$nf['uid']; $nb = [string]$nf['by']; if ($nf['at']) { $na = [long]$nf['at'] } }
      $data = $json.Serialize($c)
      [void](Invoke-Sql 'INSERT OR IGNORE INTO keep_ids (id) VALUES (?)' @($id))
      $cf = $script:custFolders[(Get-SafeName $id)]
      if (-not $cf -or (Split-Path $cf -Leaf) -ne ((Get-SafeName $name) + ' (' + (Get-SafeName $id) + ')')) { try { [void](Get-CustomerFolder $id $name) } catch { } }
      if ($photo -eq 'db:keep') {
        $have = Invoke-Sql 'SELECT 1 FROM customers WHERE id = ?' @($id)
        if ($have.Count -gt 0) {
          [void](Invoke-Sql 'UPDATE customers SET pos = ?, name = ?, email = ?, phone = ?, photo_url = ?, data = ?, updated = ?, nfc_uid = ?, nfc_by = ?, nfc_at = ? WHERE id = ?' @($pos, $name, $email, $phone, $purl, $data, $now, $nu, $nb, $na, $id))
          $pos++
          continue
        }
        $photo = ''
      }
      $blob = $null; $type = $null
      if ($photo -is [string] -and $photo -match '^data:(image/[a-zA-Z0-9.+-]+);base64,(.*)$') {
        $type = $Matches[1]
        try { $blob = [Convert]::FromBase64String($Matches[2]) } catch { $blob = $null; $type = $null }
      }
      [void](Invoke-Sql 'INSERT OR REPLACE INTO customers (id, pos, name, email, phone, photo_url, photo, photo_type, data, updated, nfc_uid, nfc_by, nfc_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)' @($id, $pos, $name, $email, $phone, $purl, $blob, $type, $data, $now, $nu, $nb, $na))
      Save-Profile $id $name $blob $type
      $pos++
    }
    [void](Invoke-Sql 'DELETE FROM customers WHERE id NOT IN (SELECT id FROM keep_ids)' @())
    [void](Invoke-Sql 'COMMIT' @())
  } catch {
    try { [void](Invoke-Sql 'ROLLBACK' @()) } catch { }
    throw
  }
}

function Repair-PictureUrl([string]$u) {
  # Share links from Google Drive and Dropbox point at a web page, not the picture itself.
  if ($u -match 'drive\.google\.com/file/d/([^/?#]+)') { return 'https://drive.google.com/uc?export=download&id=' + $Matches[1] }
  if ($u -match 'drive\.google\.com/open\?id=([^&#]+)') { return 'https://drive.google.com/uc?export=download&id=' + $Matches[1] }
  if ($u -match '^https?://(www\.)?dropbox\.com/') { if ($u -match '[?&]dl=0') { return ($u -replace 'dl=0', 'dl=1') } elseif ($u -notmatch '[?&](dl|raw)=') { if ($u.Contains('?')) { return $u + '&dl=1' } else { return $u + '?dl=1' } } }
  return $u
}

function Get-Picture([string]$u) {
  if ($u -notmatch '^https?://') { throw 'Not a web address' }
  $u = Repair-PictureUrl $u
  $req = [System.Net.HttpWebRequest]::Create($u)
  $req.Timeout = 20000
  $req.ReadWriteTimeout = 20000
  $req.AllowAutoRedirect = $true
  $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) TouchPOS/' + $helperVersion
  $req.Accept = 'image/*,*/*;q=0.8'
  try { $resp = $req.GetResponse() } catch [System.Net.WebException] {
    if ($_.Exception.Response) { throw ('The site answered ' + [int]$_.Exception.Response.StatusCode) }
    throw ('Could not reach the site: ' + $_.Exception.Message)
  }
  try {
    $ct = [string]$resp.ContentType
    $in = $resp.GetResponseStream()
    $ms = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 65536
    while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
      $ms.Write($buf, 0, $n)
      if ($ms.Length -gt 20MB) { throw 'The picture is larger than 20 MB' }
    }
    $bytes = $ms.ToArray()
  } finally { $resp.Close() }
  if ($ct -match '^text/html') { throw 'That address is a web page, not a picture' }
  if ($ct -notmatch '^image/') { $ct = 'application/octet-stream' }
  return @{ type = ($ct -split ';')[0]; bytes = $bytes }
}


# ---- 1.7.0: customer folders, backups, email and the audit log ----
$filesDir = Join-Path $dataDir 'Files'
$custDir = Join-Path $filesDir 'Customers'
$autoDir = Join-Path $filesDir 'Backups\Automatic'
$fullDir = Join-Path $filesDir 'Backups\Full'
$smtpFile = Join-Path $dataDir 'smtp.json'
foreach ($d in @($custDir, $autoDir, $fullDir)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
$script:backupState = @{ at = 0; file = ''; error = '' }

function Get-SafeName([string]$s) {
  $s = ($s -replace '[\\/:*?"<>|\x00-\x1f]', ' ').Trim().TrimEnd('.')
  $s = ($s -replace '\s+', ' ')
  if ($s.Length -gt 60) { $s = $s.Substring(0, 60).Trim() }
  if (-not $s) { $s = 'Customer' }
  return $s
}
function Get-NowMs { return [long]([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalMilliseconds }

# Each customer has a folder "Name (ID)". It follows name changes; folders of removed customers move to _Removed.
$script:custFolders = @{}
function Update-FolderIndex {
  $script:custFolders = @{}
  foreach ($d in Get-ChildItem -LiteralPath $custDir -Directory -ErrorAction SilentlyContinue) {
    if ($d.Name -ne '_Removed' -and $d.Name -match '\(([^()]+)\)$') { $script:custFolders[$Matches[1]] = $d.FullName }
  }
}
function Get-CustomerFolder([string]$id, [string]$name) {
  $sid = Get-SafeName $id
  $want = Join-Path $custDir ((Get-SafeName $name) + ' (' + $sid + ')')
  $have = $script:custFolders[$sid]
  if ($have -and -not (Test-Path -LiteralPath $have)) { $have = $null }
  if ($have -and $have -ne $want -and -not (Test-Path -LiteralPath $want)) {
    try { Rename-Item -LiteralPath $have -NewName (Split-Path $want -Leaf); $have = $want } catch { Write-Log ('Could not rename folder ' + $have + ': ' + $_.Exception.Message) }
  }
  if (-not $have) { New-Item -ItemType Directory -Force -Path $want | Out-Null; $have = $want }
  $script:custFolders[$sid] = $have
  return $have
}
function Save-Profile([string]$id, [string]$name, [byte[]]$blob, [string]$type) {
  try {
    $f = Get-CustomerFolder $id $name
    Get-ChildItem -LiteralPath $f -Filter 'profile.*' -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    $ext = '.jpg'; if ($type -match 'png') { $ext = '.png' } elseif ($type -match 'webp') { $ext = '.webp' } elseif ($type -match 'gif') { $ext = '.gif' }
    if ($blob -and $blob.Length) { Write-DataFile (Join-Path $f ('profile' + $ext)) $blob }
  } catch { Write-Log ('Profile picture for ' + $id + ' not saved: ' + $_.Exception.Message) }
}
function Sync-CustomerFolders {
  try {
    Update-FolderIndex
    $byId = @{}
    foreach ($d in Get-ChildItem -LiteralPath $custDir -Directory -ErrorAction SilentlyContinue) { if ($d.Name -ne '_Removed' -and $d.Name -match '\(([^()]+)\)$') { if (-not $byId[$Matches[1]]) { $byId[$Matches[1]] = @() }; $byId[$Matches[1]] += $d } }
    $rows = Invoke-Sql 'SELECT id, name, photo, photo_type FROM customers' @()
    $ids = @{}
    foreach ($r in $rows) {
      $id = [string]$r[0]; $ids[(Get-SafeName $id)] = 1
      $f = Get-CustomerFolder $id ([string]$r[1])
      # the same customer in more than one folder (after a restore or rename): merge into one
      foreach ($dup in @($byId[(Get-SafeName $id)]) | Where-Object { $_ -and $_.FullName -ne $f -and (Test-Path -LiteralPath $_.FullName) }) {
        foreach ($x in Get-ChildItem -LiteralPath $dup.FullName -File) {
          $to = Join-Path $f $x.Name
          if (Test-Path -LiteralPath $to) { if ($x.Name -like 'profile.*' -or (Get-FileHash -LiteralPath $to).Hash -eq (Get-FileHash -LiteralPath $x.FullName).Hash) { continue }; $to = Join-Path $f ([IO.Path]::GetFileNameWithoutExtension($x.Name) + ' (earlier)' + $x.Extension) }
          if (-not (Test-Path -LiteralPath $to)) { Move-Item -LiteralPath $x.FullName -Destination $to }
        }
        Remove-Item -LiteralPath $dup.FullName -Recurse -Force -ErrorAction SilentlyContinue
      }
      if ($r[2] -is [byte[]] -and $r[2].Length -and -not (Get-ChildItem -LiteralPath $f -Filter 'profile.*' -File -ErrorAction SilentlyContinue)) { Save-Profile $id ([string]$r[1]) $r[2] ([string]$r[3]) }
    }
    $gone = Join-Path $custDir '_Removed'
    foreach ($d in Get-ChildItem -LiteralPath $custDir -Directory -ErrorAction SilentlyContinue) {
      if ($d.Name -eq '_Removed') { continue }
      if ($d.Name -match '\(([^()]+)\)$' -and -not $ids.ContainsKey($Matches[1])) {
        New-Item -ItemType Directory -Force -Path $gone | Out-Null
        $to = Join-Path $gone $d.Name; if (Test-Path -LiteralPath $to) { $to = $to + ' ' + (Get-Date).ToString('yyyyMMddHHmmss') }
        try { Move-Item -LiteralPath $d.FullName -Destination $to } catch { }
      }
    }
  } catch { Write-Log ('Customer folders not synced: ' + $_.Exception.Message) }
}
function Save-CustomerFile([string]$id, [string]$name, [string]$file, [byte[]]$bytes) {
  $f = Get-CustomerFolder $id $name
  $leaf = Get-SafeName ([IO.Path]::GetFileNameWithoutExtension($file))
  $ext = [IO.Path]::GetExtension($file); if ($ext -notmatch '^\.[a-zA-Z0-9]{1,5}$') { $ext = '.pdf' }
  $path = Join-Path $f ($leaf + $ext)
  Write-DataFile $path $bytes
  return $path
}

function Copy-Database([string]$to) {
  [void](Invoke-Sql 'PRAGMA wal_checkpoint(TRUNCATE)' @())
  [IO.File]::Copy($dbFile, $to, $true)
}

# Email settings live in smtp.json beside the database, outside every backup and export.
# The password is encrypted for this computer (Windows DPAPI) and never sent back to the page.
function Get-Smtp {
  if (-not (Test-Path -LiteralPath $smtpFile)) { return @{} }
  try { return $json.DeserializeObject([IO.File]::ReadAllText($smtpFile)) } catch { return @{} }
}
function Get-SmtpPass($s) {
  if (-not $s['pass']) { return '' }
  try { return $utf8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String([string]$s['pass']), $null, 'LocalMachine')) } catch { return '' }
}
function Set-Smtp([string]$body) {
  $n = $json.DeserializeObject($body); $o = Get-Smtp
  foreach ($k in @('provider', 'host', 'port', 'security', 'user', 'from', 'fromName', 'replyTo')) { if ($n.ContainsKey($k)) { $o[$k] = [string]$n[$k] } }
  if ($n['resendKey']) { $o['resendKey'] = [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($utf8.GetBytes([string]$n['resendKey']), $null, 'LocalMachine')) }
  if ($n['clearKey']) { $o['resendKey'] = '' }
  if ($n['pass']) { $o['pass'] = [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($utf8.GetBytes([string]$n['pass']), $null, 'LocalMachine')) }
  if ($n['clearPass']) { $o['pass'] = '' }
  [IO.File]::WriteAllText($smtpFile, $json.Serialize($o))
}
function Add-Mail($m, $s, [string]$pass) {
  $j = New-Object Mailer+Job
  if (([string]$s['provider']) -eq 'resend') { $j.Provider = 'resend'; try { $j.ApiKey = $utf8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String([string]$s['resendKey']), $null, 'LocalMachine')) } catch { } }
  $j.ReplyTo = [string]$s['replyTo']
  $j.Host = [string]$s['host']; $port = 587; [void][int]::TryParse([string]$s['port'], [ref]$port); $j.Port = $port
  $j.Ssl = ([string]$s['security']) -ne 'none'; $j.User = [string]$s['user']; $j.Pass = $pass
  $j.From = [string]$s['from']; $j.FromName = [string]$s['fromName']
  $j.To = [string]$m['to']; $j.Subject = [string]$m['subject']; $j.Text = [string]$m['text']; $j.Html = [string]$m['html']; $j.Batch = [string]$m['batch']
  foreach ($a in @($m['att'])) { if ($a -and $a['b64']) { $j.AttNames.Add([string]$a['name']); $j.AttData.Add([Convert]::FromBase64String([string]$a['b64'])) } }
  return [Mailer]::Add($j)
}

# Audit log: entries can be added and read, never changed or removed. Each one carries a SHA-256 hash of
# itself and the one before, so a change made to the file outside the app shows up when the chain is checked.
$script:sha = [Security.Cryptography.SHA256]::Create()
function Get-AuditHash([object[]]$f) {
  $b = $script:sha.ComputeHash($utf8.GetBytes(($f | ForEach-Object { [string]$_ }) -join [string][char]31))
  return (($b | ForEach-Object { $_.ToString('x2') }) -join '')
}
$auditCols = @('user_id', 'user_name', 'role', 'method', 'auth_by', 'category', 'action', 'target', 'summary', 'detail')
function Add-Audit($e) {
  $prev = ''; $last = Invoke-Sql 'SELECT hash FROM audit ORDER BY id DESC LIMIT 1' @(); if ($last.Count) { $prev = [string]$last[0][0] }
  $at = Get-NowMs
  $vals = @($at) + @($auditCols | ForEach-Object { $v = $e[$_]; if ($null -eq $v) { '' } elseif ($v -is [string]) { $v } else { $json.Serialize($v) } })
  $hash = Get-AuditHash (@($vals) + @($prev))
  [void](Invoke-Sql ('INSERT INTO audit (at, ' + ($auditCols -join ', ') + ', prev, hash) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)') (@($vals) + @($prev, $hash)))
}
function Test-AuditChain {
  $prev = ''; $n = 0
  foreach ($r in (Invoke-Sql ('SELECT id, at, ' + ($auditCols -join ', ') + ', prev, hash FROM audit ORDER BY id') @())) {
    $n++
    $vals = @($r[1..11]); if ([string]$r[12] -ne $prev -or (Get-AuditHash (@($vals) + @($prev))) -ne [string]$r[13]) { return @{ ok = $false; count = $n; bad = $r[0] } }
    $prev = [string]$r[13]
  }
  return @{ ok = $true; count = $n; bad = 0 }
}


# ---- 2.0.0: data password and encryption ----
# security.json holds a random data key twice: sealed with the data password (PBKDF2-SHA256) and with Windows DPAPI
# for this computer, so the helper can save receipts and backups without asking, while people must enter the password
# to browse, export or decrypt. With encryption on, files in Files\Customers and Files\Backups end in .enc.
$secFile = Join-Path $dataDir 'security.json'
$bkRoot = Join-Path $filesDir 'Backups'
$poolDir = Join-Path $bkRoot 'Images'
$importDir = Join-Path $bkRoot 'Imported'
$exportDir = Join-Path $filesDir 'Exports'
$script:dek = $null; $script:secOn = $false; $script:unlockUntil = 0
function Get-Sec { if (-not (Test-Path -LiteralPath $secFile)) { return @{} }; try { return $json.DeserializeObject([IO.File]::ReadAllText($secFile)) } catch { return @{} } }
function Save-Sec($o) { [IO.File]::WriteAllText($secFile, $json.Serialize($o)) }
function Initialize-Sec {
  $s = Get-Sec; $script:secOn = [bool]$s['on']; $script:dek = $null
  if ($s['dekMachine']) { try { $script:dek = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String([string]$s['dekMachine']), $null, 'LocalMachine') } catch { Write-Log 'Data key could not be opened on this computer' } }
}
function Test-HasPassword { return [bool]((Get-Sec)['dekPw']) }
function Get-DekFromPassword([string]$pw, $s) {
  if (-not $s) { $s = Get-Sec }
  if (-not $s['dekPw']) { return $null }
  try { return [Vault]::Dec([Convert]::FromBase64String([string]$s['dekPw']), [Vault]::Derive($pw, [Convert]::FromBase64String([string]$s['salt']), [int]$s['iters'])) } catch { return $null }
}
function Test-Unlocked { if (-not (Test-HasPassword)) { return $true }; return ((Get-NowMs) -lt $script:unlockUntil) }
function Assert-Unlocked { if (-not (Test-Unlocked)) { throw 'Locked. Enter the data password first.' } }
function Get-KeyInfo { $s = Get-Sec; if (-not $s['dekPw']) { return $null }; return @{ salt = $s['salt']; iters = $s['iters']; dekPw = $s['dekPw']; note = 'Touch POS backup key. The data password opens it.' } }
function Set-DataPassword([string]$old, [string]$new) {
  if ($new.Length -lt 8) { throw 'The password must be at least 8 characters.' }
  $s = Get-Sec
  if ($s['dekPw']) { $dek = Get-DekFromPassword $old $s; if (-not $dek) { throw 'The current password is wrong.' } }
  else { $dek = [Vault]::Random(32) }
  $salt = [Vault]::Random(16); $iters = 210000
  $s['salt'] = [Convert]::ToBase64String($salt); $s['iters'] = $iters
  $s['dekPw'] = [Convert]::ToBase64String([Vault]::Enc($dek, [Vault]::Derive($new, $salt, $iters)))
  $s['dekMachine'] = [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($dek, $null, 'LocalMachine'))
  if (-not $s.ContainsKey('on')) { $s['on'] = $false }
  Save-Sec $s; Initialize-Sec
}
function Get-SecuredFiles { foreach ($d in @($custDir, $bkRoot)) { if (Test-Path -LiteralPath $d) { Get-ChildItem -LiteralPath $d -Recurse -File | Where-Object { $_.Name -ne 'keyinfo.json' } } } }
function Set-Encryption([bool]$on, [string]$pw) {
  $s = Get-Sec; $dek = Get-DekFromPassword $pw $s
  if (-not $dek) { throw 'The password is wrong.' }
  $n = 0
  foreach ($f in @(Get-SecuredFiles)) {
    try {
      if ($on -and $f.Extension -ne '.enc') { [IO.File]::WriteAllBytes($f.FullName + '.enc', [Vault]::Enc([IO.File]::ReadAllBytes($f.FullName), $dek)); Remove-Item -LiteralPath $f.FullName -Force; $n++ }
      elseif (-not $on -and $f.Extension -eq '.enc') { $to = $f.FullName.Substring(0, $f.FullName.Length - 4); [IO.File]::WriteAllBytes($to, [Vault]::Dec([IO.File]::ReadAllBytes($f.FullName), $dek)); Remove-Item -LiteralPath $f.FullName -Force; $n++ }
    } catch { Write-Log ('Encryption change skipped ' + $f.FullName + ': ' + $_.Exception.Message) }
  }
  $s['on'] = $on; Save-Sec $s; Initialize-Sec
  return $n
}
function Remove-DataPassword([string]$pw) {
  if (-not (Get-DekFromPassword $pw)) { throw 'The password is wrong.' }
  if ($script:secOn) { [void](Set-Encryption $false $pw) }
  Remove-Item -LiteralPath $secFile -Force; Initialize-Sec; $script:unlockUntil = 0
}
# Files under Customers and Backups go through these two, so encryption is applied in one place.
function Write-DataFile([string]$path, [byte[]]$bytes) {
  $dir = Split-Path $path; if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  if ($script:secOn -and $script:dek) {
    [IO.File]::WriteAllBytes($path + '.enc', [Vault]::Enc($bytes, $script:dek))
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
  } else {
    [IO.File]::WriteAllBytes($path, $bytes)
    if (Test-Path -LiteralPath ($path + '.enc')) { Remove-Item -LiteralPath ($path + '.enc') -Force }
  }
}
function Read-DataFile([string]$path) {
  if (Test-Path -LiteralPath ($path + '.enc')) {
    if (-not $script:dek) { throw 'This file is encrypted and the data key is not available on this computer.' }
    return [Vault]::Dec([IO.File]::ReadAllBytes($path + '.enc'), $script:dek)
  }
  if (Test-Path -LiteralPath $path) { return [IO.File]::ReadAllBytes($path) }
  throw ('Missing file: ' + (Split-Path $path -Leaf))
}
function Test-DataFile([string]$path) { return ((Test-Path -LiteralPath $path) -or (Test-Path -LiteralPath ($path + '.enc'))) }
function Get-PlainName([string]$n) { if ($n.EndsWith('.enc')) { return $n.Substring(0, $n.Length - 4) }; return $n }

# ---- 2.0.0: backups as JSON and CSV ----
# The page builds backup.json and the CSV tables; the helper writes them (encrypted when that is on), keeps a copy of
# the database, and stores pictures by content in Backups\Images so automatic backups only add pictures that changed.
# A full backup also copies its pictures and every customer folder inside itself, so it can be moved elsewhere.
function Test-BackupName([string]$n) { if ($n -notmatch '^[\w .()-]+$') { throw 'Unknown backup' } }
function Get-BackupDir([string]$kind, [string]$name) {
  Test-BackupName $name
  switch ($kind) { 'full' { return (Join-Path $fullDir $name) } 'auto' { return (Join-Path $autoDir $name) } 'import' { return (Join-Path $importDir $name) } }
  throw 'Unknown backup kind'
}
function Start-Backup([string]$kind) {
  $stamp = (Get-Date).ToString('yyyy-MM-dd HHmmss')
  $base = $autoDir; if ($kind -eq 'full') { $base = $fullDir }
  $dir = Join-Path $base $stamp; $i = 2; while (Test-Path -LiteralPath $dir) { $dir = (Join-Path $base $stamp) + ' ' + $i; $i++ }
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  $tmp = Join-Path $dataDir ('backup-' + [guid]::NewGuid().ToString('N') + '.db')
  try { Copy-Database $tmp; Write-DataFile (Join-Path $dir 'touchpos.db') ([IO.File]::ReadAllBytes($tmp)) } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
  $ki = Get-KeyInfo; if ($ki) { [IO.File]::WriteAllText((Join-Path $dir 'keyinfo.json'), $json.Serialize($ki)) }
  if ($kind -eq 'full') { Copy-Item -LiteralPath $custDir -Destination (Join-Path $dir 'Customer folders') -Recurse -Force }
  return (Split-Path $dir -Leaf)
}
function Complete-Backup([string]$kind, [string]$name, [int]$keep) {
  $dir = Get-BackupDir $kind $name
  [IO.File]::WriteAllText((Join-Path $dir 'complete.txt'), (Get-Date).ToString('o'))
  if ($kind -eq 'auto') {
    if ($keep -lt 1) { $keep = 30 }
    Get-ChildItem -LiteralPath $autoDir -Directory | Sort-Object Name -Descending | Select-Object -Skip $keep | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    Get-ChildItem -LiteralPath $autoDir -Filter '*.db' -File | Sort-Object LastWriteTime -Descending | Select-Object -Skip $keep | Remove-Item -Force -ErrorAction SilentlyContinue
  }
  $script:backupState = @{ at = (Get-NowMs); file = $name; error = '' }
}
function Get-Backups {
  $o = @()
  foreach ($pair in @(@('auto', $autoDir), @('full', $fullDir), @('import', $importDir))) {
    foreach ($d in Get-ChildItem -LiteralPath $pair[1] -Directory -ErrorAction SilentlyContinue) {
      $fmt = @(); if (Test-DataFile (Join-Path $d.FullName 'backup.json')) { $fmt += 'json' }; if (Test-DataFile (Join-Path $d.FullName 'csv\customers.csv')) { $fmt += 'csv' }; if (Test-DataFile (Join-Path $d.FullName 'touchpos.db')) { $fmt += 'db' }
      if (-not $fmt.Count) { continue }
      $done = (Test-Path -LiteralPath (Join-Path $d.FullName 'complete.txt')) -or $pair[0] -eq 'import'
      $sz = 0L; foreach ($f in Get-ChildItem -LiteralPath $d.FullName -Recurse -File -ErrorAction SilentlyContinue) { $sz += $f.Length }
      $o += @{ name = $d.Name; kind = $pair[0]; formats = $fmt; complete = $done; enc = [bool](Get-ChildItem -LiteralPath $d.FullName -Filter '*.enc' -File -ErrorAction SilentlyContinue); at = [long]($d.CreationTimeUtc - [DateTime]'1970-01-01').TotalMilliseconds; size = $sz }
    }
  }
  foreach ($f in Get-ChildItem -LiteralPath $autoDir -Filter '*.db' -File -ErrorAction SilentlyContinue) { $o += @{ name = $f.Name; kind = 'auto'; formats = @('db'); complete = $true; enc = $false; at = [long]($f.LastWriteTimeUtc - [DateTime]'1970-01-01').TotalMilliseconds; size = $f.Length } }
  return @($o | Sort-Object { $_.at } -Descending)
}
function Get-BackupFile([string]$kind, [string]$name, [string]$f) {
  if ($f -notmatch '^[\w .()/-]+$' -or $f -match '\.\.') { throw 'Unknown file' }
  $f = $f -replace '/', '\'
  if ($kind -eq 'pool') { return Read-DataFile (Join-Path $poolDir (Split-Path $f -Leaf)) }
  $dir = Get-BackupDir $kind $name
  $p = Join-Path $dir $f
  if ($f -like 'images\*' -and -not (Test-DataFile $p)) { $p = Join-Path $poolDir (Split-Path $f -Leaf) }
  return Read-DataFile $p
}
# Database-copy restore (also used for old 1.7 backups): replaces every table from the copy.
function Restore-Database([string]$kind, [string]$name) {
  if ($name.EndsWith('.db')) { Test-BackupName $name; $bytes = [IO.File]::ReadAllBytes((Join-Path $autoDir $name)) }
  else { $bytes = Read-DataFile (Join-Path (Get-BackupDir $kind $name) 'touchpos.db') }
  $safety = Start-Backup 'auto'; Complete-Backup 'auto' $safety 1000
  $src = Join-Path $dataDir ('restore-' + [guid]::NewGuid().ToString('N') + '.db'); [IO.File]::WriteAllBytes($src, $bytes)
  [void](Invoke-Sql 'ATTACH DATABASE ? AS b' @($src))
  try {
    $mine = @(foreach ($x in (Invoke-Sql 'PRAGMA main.table_info(customers)' @())) { [string]$x[1] })
    $theirs = @(foreach ($x in (Invoke-Sql 'PRAGMA b.table_info(customers)' @())) { [string]$x[1] })
    $cols = ($mine | Where-Object { $theirs -contains $_ }) -join ', '
    $hasJobs = [bool](Invoke-Sql "SELECT 1 FROM b.sqlite_master WHERE name = 'mail_jobs'" @()).Count
    [void](Invoke-Sql 'BEGIN' @())
    try {
      [void](Invoke-Sql 'DELETE FROM main.kv' @())
      [void](Invoke-Sql 'INSERT INTO main.kv (k, v) SELECT k, v FROM b.kv' @())
      [void](Invoke-Sql 'DELETE FROM main.customers' @())
      [void](Invoke-Sql ('INSERT INTO main.customers (' + $cols + ') SELECT ' + $cols + ' FROM b.customers') @())
      if ($hasJobs) { [void](Invoke-Sql 'DELETE FROM main.mail_jobs' @()); [void](Invoke-Sql 'INSERT INTO main.mail_jobs SELECT * FROM b.mail_jobs' @()) }
      [void](Invoke-Sql 'COMMIT' @())
    } catch { try { [void](Invoke-Sql 'ROLLBACK' @()) } catch { }; throw }
  } finally { [void](Invoke-Sql 'DETACH DATABASE b' @()); Remove-Item -LiteralPath $src -Force -ErrorAction SilentlyContinue }
  Restore-CustomerFolders $kind $name
  return $safety
}
function Restore-CustomerFolders([string]$kind, [string]$name) {
  if ($name.EndsWith('.db')) { Sync-CustomerFolders; return }
  $cf = Join-Path (Get-BackupDir $kind $name) 'Customer folders'
  if (Test-Path -LiteralPath $cf) { Get-ChildItem -LiteralPath $cf | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $custDir -Recurse -Force } }
  Sync-CustomerFolders
}
# Audit and scheduled email rows from a JSON or CSV backup. The audit rows keep their original hashes,
# so the chain check still works after a restore; the restore itself is then logged on top.
function Restore-Rows([string]$body) {
  $d = $json.DeserializeObject($body)
  [void](Invoke-Sql 'BEGIN' @())
  try {
    if ($null -ne $d['audit']) {
      [void](Invoke-Sql 'DELETE FROM audit' @())
      foreach ($e in @($d['audit'])) { [void](Invoke-Sql ('INSERT INTO audit (id, at, ' + ($auditCols -join ', ') + ', prev, hash) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)') (@([long]$e['id'], [long]$e['at']) + @($auditCols | ForEach-Object { [string]$e[$_] }) + @([string]$e['prev'], [string]$e['hash']))) }
    }
    if ($null -ne $d['jobs']) {
      [void](Invoke-Sql 'DELETE FROM mail_jobs' @())
      foreach ($j in @($d['jobs'])) { [void](Invoke-Sql ('INSERT INTO mail_jobs (' + ($jobCols -join ', ') + ') VALUES (' + (($jobCols | ForEach-Object { '?' }) -join ', ') + ')') @($jobCols | ForEach-Object { $v = $j[$_]; if ($null -eq $v) { '' } elseif ($_ -in @('id', 'created', 'due', 'sent', 'failed')) { [long]$v } else { [string]$v } })) }
    }
    [void](Invoke-Sql 'COMMIT' @())
  } catch { try { [void](Invoke-Sql 'ROLLBACK' @()) } catch { }; throw }
}

# ---- 2.0.0: scheduled emails (closure notices) ----
# Jobs live in the database, so they are in every backup and still go out after the app restarts.
$jobCols = @('id', 'created', 'created_by', 'due', 'status', 'subject', 'body', 'closure_key', 'sent', 'failed', 'info')
$script:jobTrack = @{}; $script:nextTick = 0
function Get-Jobs { return @(foreach ($r in (Invoke-Sql ('SELECT ' + ($jobCols -join ', ') + ' FROM mail_jobs ORDER BY due DESC, id DESC') @())) { $o = @{}; for ($i = 0; $i -lt $jobCols.Count; $i++) { $o[$jobCols[$i]] = $r[$i] }; $o }) }
function Set-Job([string]$body) {
  $d = $json.DeserializeObject($body); $id = 0L; [void][long]::TryParse([string]$d['id'], [ref]$id)
  if ($id -eq 0) {
    [void](Invoke-Sql 'INSERT INTO mail_jobs (created, created_by, due, status, subject, body, closure_key, sent, failed, info) VALUES (?, ?, ?, ?, ?, ?, ?, 0, 0, ?)' @((Get-NowMs), [string]$d['created_by'], [long]$d['due'], 'scheduled', [string]$d['subject'], [string]$d['body'], [string]$d['closure_key'], ''))
    $id = (Invoke-Sql 'SELECT last_insert_rowid()' @())[0][0]
  } else {
    $cur = Invoke-Sql 'SELECT status FROM mail_jobs WHERE id = ?' @($id); if (-not $cur.Count) { throw 'That scheduled email no longer exists.' }
    if ([string]$cur[0][0] -ne 'scheduled') { throw 'That email has already been sent or cancelled.' }
    if ($d['status'] -eq 'cancelled') { [void](Invoke-Sql 'UPDATE mail_jobs SET status = ? WHERE id = ?' @('cancelled', $id)) }
    else {
      foreach ($k in @('subject', 'body')) { if ($d.ContainsKey($k)) { [void](Invoke-Sql ('UPDATE mail_jobs SET ' + $k + ' = ? WHERE id = ?') @([string]$d[$k], $id)) } }
      if ($d.ContainsKey('due')) { [void](Invoke-Sql 'UPDATE mail_jobs SET due = ? WHERE id = ?' @([long]$d['due'], $id)) }
      if ($d['now']) { [void](Invoke-Sql 'UPDATE mail_jobs SET due = ? WHERE id = ?' @((Get-NowMs), $id)); $script:nextTick = 0 }
    }
  }
  return $id
}
function Get-MailConfig {
  $s = Get-Smtp
  if (([string]$s['provider']) -eq 'resend') { if (-not $s['resendKey'] -or -not $s['from']) { return $null } }
  elseif (-not $s['host'] -or -not $s['from']) { return $null }
  return $s
}
function Invoke-JobTick {
  if ((Get-NowMs) -lt $script:nextTick) { return }
  $script:nextTick = (Get-NowMs) + 20000
  try {
    foreach ($r in (Invoke-Sql 'SELECT id, subject, body, created_by FROM mail_jobs WHERE status = ? AND due <= ?' @('scheduled', (Get-NowMs)))) {
      $id = [long]$r[0]; $s = Get-MailConfig
      if (-not $s) { [void](Invoke-Sql 'UPDATE mail_jobs SET status = ?, info = ? WHERE id = ?' @('failed', 'Email is not set up.', $id)); Add-Audit @{ user_name = 'Scheduled email'; category = 'Email'; action = 'Scheduled email failed'; target = [string]$r[1]; summary = 'Email is not set up.' }; continue }
      $pass = Get-SmtpPass $s; $seen = @{}; $ids = @()
      foreach ($c in (Invoke-Sql "SELECT name, email FROM customers WHERE email LIKE '%_@_%._%'" @())) {
        $e = ([string]$c[1]).Trim(); if ($seen[$e.ToLower()]) { continue }; $seen[$e.ToLower()] = 1
        $ids += Add-Mail @{ to = $e; subject = [string]$r[1]; text = ([string]$r[2]).Replace('{name}', [string]$c[0]); batch = 'job-' + $id } $s $pass
      }
      $script:jobTrack[[string]$id] = $ids
      [void](Invoke-Sql 'UPDATE mail_jobs SET status = ?, info = ? WHERE id = ?' @('sending', ([string]$ids.Count + ' recipients'), $id))
      Add-Audit @{ user_name = 'Scheduled email'; category = 'Email'; action = 'Scheduled email started'; target = [string]$r[1]; summary = ([string]$ids.Count + ' customers. Scheduled by ' + [string]$r[3]) }
    }
    foreach ($k in @($script:jobTrack.Keys)) {
      $sent = 0; $fail = 0; $open = 0; $errs = @()
      foreach ($m in $script:jobTrack[$k]) { $j = [Mailer]::Get($m); if (-not $j) { continue }; if ($j.State -eq 'sent') { $sent++ } elseif ($j.State -eq 'failed') { $fail++; if ($errs.Count -lt 3) { $errs += ($j.To + ': ' + $j.Error) } } else { $open++ } }
      [void](Invoke-Sql 'UPDATE mail_jobs SET sent = ?, failed = ? WHERE id = ?' @($sent, $fail, [long]$k))
      if ($open -eq 0) {
        $script:jobTrack.Remove($k)
        [void](Invoke-Sql 'UPDATE mail_jobs SET status = ?, info = ? WHERE id = ?' @('sent', ($errs -join '; '), [long]$k))
        Add-Audit @{ user_name = 'Scheduled email'; category = 'Email'; action = 'Scheduled email finished'; target = ('Job ' + $k); summary = ([string]$sent + ' sent, ' + [string]$fail + ' failed'); detail = ($errs -join "`n") }
      }
    }
  } catch { Write-Log ('Scheduled email check failed: ' + $_.Exception.Message) }
}

# ---- 2.0.0: customer visits (taps and customer choices), for the traffic charts ----
function Add-Visit([string]$body) { $d = $json.DeserializeObject($body); [void](Invoke-Sql 'INSERT INTO visits (at, cid, via) VALUES (?, ?, ?)' @((Get-NowMs), [string]$d['cid'], [string]$d['via'])) }

# ---- 2.0.0: Xero (optional) ----
# OAuth 2.0 with PKCE. Tokens are encrypted for this computer (DPAPI) in xero.json, outside every backup.
$xeroFile = Join-Path $dataDir 'xero.json'
$script:xeroAuth = $null
function Get-Xero { if (-not (Test-Path -LiteralPath $xeroFile)) { return @{} }; try { return $json.DeserializeObject([IO.File]::ReadAllText($xeroFile)) } catch { return @{} } }
function Save-Xero($o) { [IO.File]::WriteAllText($xeroFile, $json.Serialize($o)) }
function Protect-Text([string]$t) { return [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($utf8.GetBytes($t), $null, 'LocalMachine')) }
function Unprotect-Text([string]$t) { if (-not $t) { return '' }; try { return $utf8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($t), $null, 'LocalMachine')) } catch { return '' } }
function Get-B64Url([byte[]]$b) { return ([Convert]::ToBase64String($b)).TrimEnd('=').Replace('+', '-').Replace('/', '_') }
function Get-XeroRedirect { return ('http://localhost:' + $port + '/xero/callback') }
function Start-XeroConnect {
  $x = Get-Xero; if (-not $x['clientId']) { throw 'Enter the Xero client ID first.' }
  $ver = Get-B64Url ([Vault]::Random(32)); $state = Get-B64Url ([Vault]::Random(16))
  $ch = Get-B64Url ($script:sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($ver)))
  $script:xeroAuth = @{ ver = $ver; state = $state; at = (Get-NowMs) }
  $scope = 'openid profile email offline_access accounting.transactions accounting.contacts accounting.settings'
  return ('https://login.xero.com/identity/connect/authorize?response_type=code&client_id=' + [uri]::EscapeDataString([string]$x['clientId']) + '&redirect_uri=' + [uri]::EscapeDataString((Get-XeroRedirect)) + '&scope=' + [uri]::EscapeDataString($scope) + '&state=' + $state + '&code_challenge=' + $ch + '&code_challenge_method=S256')
}
function Invoke-XeroToken([hashtable]$form) {
  $x = Get-Xero; $form['client_id'] = [string]$x['clientId']
  $sec = Unprotect-Text ([string]$x['clientSecret']); if ($sec) { $form['client_secret'] = $sec }
  $t = Invoke-RestMethod -Method Post -Uri 'https://identity.xero.com/connect/token' -Body $form -ContentType 'application/x-www-form-urlencoded' -TimeoutSec 30
  $x['access'] = Protect-Text ([string]$t.access_token); $x['refresh'] = Protect-Text ([string]$t.refresh_token); $x['expires'] = (Get-NowMs) + ([long]$t.expires_in * 1000)
  Save-Xero $x
}
function Complete-XeroConnect([string]$code, [string]$state) {
  if (-not $script:xeroAuth -or $state -ne $script:xeroAuth.state -or ((Get-NowMs) - $script:xeroAuth.at) -gt 900000) { throw 'This sign-in link has expired. Start again from Touch POS.' }
  Invoke-XeroToken @{ grant_type = 'authorization_code'; code = $code; redirect_uri = (Get-XeroRedirect); code_verifier = $script:xeroAuth.ver }
  $script:xeroAuth = $null
  $x = Get-Xero; $conns = @(Invoke-RestMethod -Uri 'https://api.xero.com/connections' -Headers @{ Authorization = 'Bearer ' + (Unprotect-Text ([string]$x['access'])) } -TimeoutSec 30)
  $x['tenants'] = @($conns | ForEach-Object { @{ id = [string]$_.tenantId; name = [string]$_.tenantName; conn = [string]$_.id } })
  if (-not $x['tenantId'] -and $conns.Count) { $x['tenantId'] = [string]$conns[0].tenantId; $x['tenantName'] = [string]$conns[0].tenantName }
  $x['error'] = ''; Save-Xero $x
}
function Get-XeroHeaders {
  $x = Get-Xero; if (-not $x['refresh']) { throw 'Xero is not connected.' }
  if ([long]$x['expires'] -lt ((Get-NowMs) + 60000)) { Invoke-XeroToken @{ grant_type = 'refresh_token'; refresh_token = (Unprotect-Text ([string]$x['refresh'])) }; $x = Get-Xero }
  if (-not $x['tenantId']) { throw 'Choose a Xero organisation first.' }
  return @{ Authorization = 'Bearer ' + (Unprotect-Text ([string]$x['access'])); 'xero-tenant-id' = [string]$x['tenantId']; Accept = 'application/json' }
}
function Get-XeroError($e) {
  $m = $e.Exception.Message
  try { $rd = New-Object IO.StreamReader($e.Exception.Response.GetResponseStream()); $b = $rd.ReadToEnd(); if ($b) { $d = $json.DeserializeObject($b); if ($d['Elements']) { $v = @(); foreach ($el in $d['Elements']) { foreach ($ve in @($el['ValidationErrors'])) { if ($ve) { $v += [string]$ve['Message'] } } }; if ($v.Count) { return ($v -join '; ') } }; if ($d['Message']) { return [string]$d['Message'] }; if ($d['Detail']) { return [string]$d['Detail'] } } } catch { }
  return $m
}
# Sends sales to Xero as invoices (with a payment when the payment method is mapped to a Xero account).
function Sync-Xero([string]$body) {
  $x = Get-Xero; $map = $x['map']; if (-not $map) { $map = @{} }
  $h = Get-XeroHeaders; $out = @()
  foreach ($s in @($json.DeserializeObject($body))) {
    $res = @{ id = [string]$s['id']; ok = $false }
    try {
      $c = $s['contact']; $contact = @{}
      if ($c -and $c['xeroId']) { $contact = @{ ContactID = [string]$c['xeroId'] } }
      elseif ($c -and $c['name']) { $contact = @{ Name = ([string]$c['name'] + ' (' + [string]$c['id'] + ')'); EmailAddress = [string]$c['email'] } }
      else { $contact = @{ Name = 'Walk-in customer' } }
      $lines = @(foreach ($i in @($s['items'])) {
        $d = [string]$i['name']; if ($null -ne $i['orig'] -and [string]$i['orig'] -ne '') { $d = $d + ' (normal price ' + [string]$i['orig'] + ', changed by ' + [string]$i['ovBy'] + $(if ($i['ovWhy']) { ': ' + [string]$i['ovWhy'] } else { '' }) + ')' }
        $li = @{ Description = $d; Quantity = [double]$i['qty']; UnitAmount = [double]$i['price']; AccountCode = [string]$map['sales'] }
        if ($map['tax']) { $li['TaxType'] = [string]$map['tax'] }
        $li
      })
      $day = ([DateTimeOffset]::FromUnixTimeMilliseconds([long]$s['ts'])).LocalDateTime.ToString('yyyy-MM-dd')
      $inv = @{ Type = 'ACCREC'; Contact = $contact; Date = $day; DueDate = $day; LineAmountTypes = 'Inclusive'; Reference = [string]$s['id']; Status = 'AUTHORISED'; LineItems = $lines }
      $hh = $h.Clone(); $hh['Idempotency-Key'] = 'tp-inv-' + [string]$s['id']
      $r = Invoke-RestMethod -Method Post -Uri 'https://api.xero.com/api.xro/2.0/Invoices' -Headers $hh -Body ($utf8.GetBytes($json.Serialize(@{ Invoices = @($inv) }))) -ContentType 'application/json; charset=utf-8' -TimeoutSec 60
      $iv = $r.Invoices[0]; $res.inv = [string]$iv.InvoiceID; $res.number = [string]$iv.InvoiceNumber; $res.contact = [string]$iv.Contact.ContactID
      $acct = [string]$map['pay'][[string]$s['payId']]; if (-not $acct) { $acct = [string]$map['payDefault'] }
      if ($acct -and [double]$s['total'] -gt 0) {
        $hh['Idempotency-Key'] = 'tp-pay-' + [string]$s['id']
        $p = @{ Invoice = @{ InvoiceID = $res.inv }; Account = @{ Code = $acct }; Date = $day; Amount = [double]$s['total']; Reference = [string]$s['payLabel'] }
        [void](Invoke-RestMethod -Method Put -Uri 'https://api.xero.com/api.xro/2.0/Payments' -Headers $hh -Body ($utf8.GetBytes($json.Serialize(@{ Payments = @($p) }))) -ContentType 'application/json; charset=utf-8' -TimeoutSec 60)
        $res.paid = $true
      }
      $res.ok = $true
    } catch { $res.err = Get-XeroError $_ }
    $out += $res
  }
  $x = Get-Xero; $x['last'] = (Get-NowMs); $x['error'] = (@($out | Where-Object { -not $_.ok } | ForEach-Object { $_.err }) | Select-Object -First 1); Save-Xero $x
  return $out
}
function Get-XeroStatus {
  $x = Get-Xero
  return @{ clientId = [string]$x['clientId']; hasSecret = [bool]$x['clientSecret']; connected = [bool]$x['refresh']; tenants = @(@($x['tenants']) | Where-Object { $_ }); tenantId = [string]$x['tenantId']; tenantName = [string]$x['tenantName']; map = $x['map']; auto = [bool]$x['auto']; on = [bool]$x['on']; last = [long]$x['last']; error = [string]$x['error']; redirect = (Get-XeroRedirect) }
}
function Set-XeroConfig([string]$body) {
  $d = $json.DeserializeObject($body); $x = Get-Xero
  foreach ($k in @('clientId', 'map', 'auto', 'on')) { if ($d.ContainsKey($k)) { $x[$k] = $d[$k] } }
  if ($d['clientSecret']) { $x['clientSecret'] = Protect-Text ([string]$d['clientSecret']) }
  if ($d['tenantId']) { foreach ($t in @($x['tenants'])) { if ($t -and [string]$t['id'] -eq [string]$d['tenantId']) { $x['tenantId'] = [string]$t['id']; $x['tenantName'] = [string]$t['name'] } } }
  if ($d['disconnect']) {
    try { $h = Get-XeroHeaders; foreach ($t in @($x['tenants'])) { if ($t -and $t['conn']) { [void](Invoke-RestMethod -Method Delete -Uri ('https://api.xero.com/connections/' + [string]$t['conn']) -Headers @{ Authorization = $h.Authorization } -TimeoutSec 30) } } } catch { Write-Log ('Xero disconnect: ' + $_.Exception.Message) }
    $x = Get-Xero
    foreach ($k in @('access', 'refresh', 'expires', 'tenants', 'tenantId', 'tenantName')) { $x.Remove($k) | Out-Null }
  }
  Save-Xero $x
}

function ConvertTo-Plain($o) {
  # PowerShell wraps values returned by commands; the JSON writer needs the plain values.
  if ($null -eq $o) { return $null }
  if ($o -is [System.Management.Automation.PSObject]) { $o = $o.psobject.BaseObject }
  if ($o -is [string] -or $o -is [ValueType]) { return $o }
  if ($o -is [System.Collections.IDictionary]) { $d = New-Object 'System.Collections.Generic.Dictionary[string,object]'; foreach ($k in @($o.Keys)) { $d[[string]$k] = (ConvertTo-Plain $o[$k]).psobject.BaseObject }; return $d }
  if ($o -is [System.Collections.IEnumerable]) { $l = New-Object 'System.Collections.Generic.List[object]'; foreach ($x in $o) { $l.Add((ConvertTo-Plain $x).psobject.BaseObject) }; return , $l.ToArray() }
  return [string]$o
}
function Out-Json($o) { return $json.Serialize((ConvertTo-Plain $o).psobject.BaseObject) }

function Send-Reply($stream, [int]$code, [string]$type, [byte[]]$body) {
  $reason = @{ 200 = 'OK'; 204 = 'No Content'; 400 = 'Bad Request'; 403 = 'Forbidden'; 404 = 'Not Found'; 500 = 'Server Error'; 502 = 'Bad Gateway' }[$code]
  if ($null -eq $body) { $body = New-Object byte[] 0 }
  $head = 'HTTP/1.1 ' + $code + ' ' + $reason + "`r`n" +
    'Content-Type: ' + $type + "`r`n" +
    'Content-Length: ' + $body.Length + "`r`n" +
    "Access-Control-Allow-Origin: *`r`nAccess-Control-Allow-Methods: GET, POST, OPTIONS`r`nAccess-Control-Allow-Headers: Content-Type`r`nAccess-Control-Allow-Private-Network: true`r`nCache-Control: no-store`r`nConnection: close`r`n`r`n"
  $hb = [Text.Encoding]::ASCII.GetBytes($head)
  $stream.Write($hb, 0, $hb.Length)
  if ($body.Length) { $stream.Write($body, 0, $body.Length) }
  $stream.Flush()
}
function Send-Text($stream, [int]$code, [string]$text, [string]$type) {
  if (-not $type) { $type = 'text/plain; charset=utf-8' }
  Send-Reply $stream $code $type $utf8.GetBytes($text)
}

function Read-Request($stream) {
  $ms = New-Object System.IO.MemoryStream
  $buf = New-Object byte[] 65536
  $headEnd = -1
  while ($headEnd -lt 0) {
    $n = $stream.Read($buf, 0, $buf.Length)
    if ($n -le 0) { return $null }
    $ms.Write($buf, 0, $n)
    $all = [Text.Encoding]::GetEncoding(28591).GetString($ms.GetBuffer(), 0, [int]$ms.Length)
    $headEnd = $all.IndexOf("`r`n`r`n")
    if ($headEnd -lt 0 -and $ms.Length -gt 65536) { return $null }
  }
  $lines = $all.Substring(0, $headEnd) -split "`r`n"
  $first = $lines[0] -split ' '
  $len = 0
  foreach ($l in $lines) { if ($l -match '^Content-Length:\s*(\d+)') { $len = [int]$Matches[1] } }
  $start = $headEnd + 4
  while ($ms.Length - $start -lt $len) {
    $n = $stream.Read($buf, 0, $buf.Length)
    if ($n -le 0) { break }
    $ms.Write($buf, 0, $n)
  }
  $body = $utf8.GetString($ms.GetBuffer(), $start, [Math]::Min($len, [int]$ms.Length - $start))
  $uri = [Uri]('http://127.0.0.1' + $first[1])
  return @{ method = $first[0]; path = $uri.AbsolutePath; query = [System.Web.HttpUtility]::ParseQueryString($uri.Query); body = $body }
}

function Invoke-Request($stream, $r) {
  if ($r.method -eq 'OPTIONS') { Send-Reply $stream 204 'text/plain' $null; return }
  if ($r.path -eq '/ping') { Send-Text $stream 200 ('{"app":"touchpos","version":"' + $helperVersion + '"}') 'application/json'; return }
  if ($r.path -eq '/xero/callback') {
    $msg = 'Touch POS is connected to Xero. You can close this page.'
    try { if ($r.query['error']) { throw ('Xero said: ' + [string]$r.query['error']) }; Complete-XeroConnect ([string]$r.query['code']) ([string]$r.query['state']); Add-Audit @{ user_name = 'Xero'; category = 'Settings'; action = 'Xero connected'; target = [string](Get-Xero)['tenantName'] } } catch { $msg = 'Xero connection failed. ' + $_.Exception.Message }
    Send-Text $stream 200 ('<!doctype html><meta charset="utf-8"><title>Touch POS</title><p style="font:20px Segoe UI,sans-serif;margin:40px">' + [Net.WebUtility]::HtmlEncode($msg) + '</p>') 'text/html; charset=utf-8'; return
  }
  if ($r.query['k'] -ne $key) { Send-Text $stream 403 'Wrong key'; return }
  switch ($r.path) {
    '/status' {
      $kv = (Invoke-Sql 'SELECT COUNT(*) FROM kv' @())[0][0]
      $cu = (Invoke-Sql 'SELECT COUNT(*) FROM customers' @())[0][0]
      $ph = (Invoke-Sql 'SELECT COUNT(*) FROM customers WHERE photo IS NOT NULL' @())[0][0]
      Send-Text $stream 200 ('{"kv":' + $kv + ',"customers":' + $cu + ',"photos":' + $ph + ',"file":' + $json.Serialize($dbFile) + '}') 'application/json'
    }
    '/get' {
      $n = $r.query['n']
      if ($allowedKeys -notcontains $n) { Send-Text $stream 400 'Unknown key'; return }
      if ($n -eq 'c') { $v = Get-Customers }
      else { $rows = Invoke-Sql 'SELECT v FROM kv WHERE k = ?' @($n); $v = $null; if ($rows.Count) { $v = $rows[0][0] } }
      if ($null -eq $v) { Send-Text $stream 404 'None' } else { Send-Text $stream 200 $v 'application/json' }
    }
    '/set' {
      $n = $r.query['n']
      if ($allowedKeys -notcontains $n) { Send-Text $stream 400 'Unknown key'; return }
      if ($n -eq 'c') { Set-Customers $r.body } else { [void](Invoke-Sql 'INSERT OR REPLACE INTO kv (k, v) VALUES (?, ?)' @($n, $r.body)) }
      Send-Text $stream 200 'Saved'
    }
    '/clear' {
      [void](Invoke-Sql 'DELETE FROM kv' @())
      [void](Invoke-Sql 'DELETE FROM customers' @())
      Write-Log 'All data erased from the app'
      Send-Text $stream 200 'Cleared'
    }
    '/fetch' {
      try { $p = Get-Picture ([string]$r.query['url']); Send-Reply $stream 200 $p.type $p.bytes }
      catch { Send-Text $stream 502 $_.Exception.Message }
    }
    '/nfc' {
      # Continuous NFC: the page asks for taps after the last one it saw, and may choose the reader.
      if ($null -ne $r.query['r']) { [NfcWatch]::Selected = [string]$r.query['r'] }
      $since = 0L; [void][long]::TryParse([string]$r.query['since'], [ref]$since)
      $ev = @([NfcWatch]::Since($since) | ForEach-Object { @{ seq = $_.Seq; uid = $_.Uid; reader = $_.Reader; error = $_.Error; at = $_.At } })
      $o = @{ state = [NfcWatch]::State; reader = [NfcWatch]::Active; readers = @([NfcWatch]::Readers); last = [NfcWatch]::LastSeq; taps = $ev }
      Send-Text $stream 200 ($json.Serialize($o)) 'application/json'
    }
    '/security' {
      if ($r.method -eq 'POST') {
        $d = $json.DeserializeObject($r.body); $n = 0
        switch ([string]$d['action']) {
          'password' { Set-DataPassword ([string]$d['old']) ([string]$d['new']); $script:unlockUntil = (Get-NowMs) + 900000 }
          'encrypt' { $n = Set-Encryption ([bool]$d['on']) ([string]$d['pw']) }
          'remove' { Remove-DataPassword ([string]$d['pw']) }
          'unlock' { if (-not (Get-DekFromPassword ([string]$d['pw']))) { Send-Text $stream 403 'The password is wrong.'; return }; $script:unlockUntil = (Get-NowMs) + 900000 }
          'lock' { $script:unlockUntil = 0 }
          default { throw 'Unknown action' }
        }
        Send-Text $stream 200 (Out-Json (@{ hasPassword = (Test-HasPassword); on = $script:secOn; unlocked = (Test-Unlocked); files = $n })) 'application/json'; return
      }
      Send-Text $stream 200 (Out-Json (@{ hasPassword = (Test-HasPassword); on = $script:secOn; unlocked = (Test-Unlocked); keyOk = [bool]$script:dek })) 'application/json'
    }
    '/bkstart' { Send-Text $stream 200 (Out-Json (@{ name = (Start-Backup ([string]$r.query['kind'])) })) 'application/json' }
    '/bkput' {
      $f = [string]$r.query['f']; if ($f -notmatch '^(backup\.json|csv/[a-z_]+\.csv)$') { throw 'Unknown file' }
      Write-DataFile (Join-Path (Get-BackupDir ([string]$r.query['kind']) ([string]$r.query['name'])) ($f -replace '/', '\')) ($utf8.GetBytes($r.body))
      Send-Text $stream 200 'Saved'
    }
    '/bkpool' { Send-Text $stream 200 (Out-Json (@(Get-ChildItem -LiteralPath $poolDir -File -ErrorAction SilentlyContinue | ForEach-Object { Get-PlainName $_.Name }))) 'application/json' }
    '/bkimg' {
      $n = [string]$r.query['n']; if ($n -notmatch '^[0-9a-f]{16,64}\.(jpg|png|webp|gif)$') { throw 'Unknown picture' }
      $b = [Convert]::FromBase64String($r.body)
      if (-not (Test-DataFile (Join-Path $poolDir $n))) { Write-DataFile (Join-Path $poolDir $n) $b }
      if ($r.query['name']) { Write-DataFile (Join-Path (Join-Path (Get-BackupDir ([string]$r.query['kind']) ([string]$r.query['name'])) 'images') $n) $b }
      Send-Text $stream 200 'Saved'
    }
    '/bkend' {
      $keep = 30; [void][int]::TryParse([string]$r.query['keep'], [ref]$keep)
      Complete-Backup ([string]$r.query['kind']) ([string]$r.query['name']) $keep
      Send-Text $stream 200 (Out-Json (@{ at = $script:backupState.at; name = [string]$r.query['name'] })) 'application/json'
    }
    '/bkfail' { $script:backupState = @{ at = (Get-NowMs); file = ''; error = [string]$r.body }; Write-Log ('Backup failed: ' + $r.body); Send-Text $stream 200 'Noted' }
    '/backups' { Send-Text $stream 200 (Out-Json (@{ list = @(Get-Backups); last = $script:backupState; locked = -not (Test-Unlocked) })) 'application/json' }
    '/bkfile' {
      Assert-Unlocked
      $b = Get-BackupFile ([string]$r.query['kind']) ([string]$r.query['name']) ([string]$r.query['f'])
      if ($r.query['b64']) { Send-Text $stream 200 ([Convert]::ToBase64String($b)) } else { Send-Text $stream 200 ($utf8.GetString($b)) 'text/plain; charset=utf-8' }
    }
    '/restoredb' {
      Assert-Unlocked
      $s = Restore-Database ([string]$r.query['kind']) ([string]$r.query['name'])
      Send-Text $stream 200 (Out-Json (@{ safety = $s })) 'application/json'
    }
    '/safety' { Assert-Unlocked; $n = Start-Backup 'auto'; Complete-Backup 'auto' $n 1000; Send-Text $stream 200 (Out-Json (@{ safety = $n })) 'application/json' }
    '/restorerows' { Assert-Unlocked; Restore-Rows $r.body; Send-Text $stream 200 'Restored' }
    '/restorefolders' { Assert-Unlocked; Restore-CustomerFolders ([string]$r.query['kind']) ([string]$r.query['name']); Send-Text $stream 200 'Restored' }
    '/bkimport' {
      Assert-Unlocked
      $n = [string]$r.query['name']; Test-BackupName $n
      $f = [string]$r.query['f']; if ($f -notmatch '^(backup\.json|csv/[a-z_]+\.csv|images/[0-9a-f]{16,64}\.(jpg|png|webp|gif))$') { throw 'Unknown file' }
      Write-DataFile (Join-Path (Join-Path $importDir $n) ($f -replace '/', '\')) ([Convert]::FromBase64String($r.body))
      Send-Text $stream 200 'Saved'
    }
    '/bkdecrypt' {
      $d = $json.DeserializeObject($r.body); $ki = $json.DeserializeObject([string]$d['keyinfo'])
      $dek = Get-DekFromPassword ([string]$d['pw']) $ki; if (-not $dek) { Send-Text $stream 403 'The backup password is wrong.'; return }
      Send-Text $stream 200 ([Convert]::ToBase64String([Vault]::Dec([Convert]::FromBase64String([string]$d['data']), $dek)))
    }
    '/bkexport' {
      Assert-Unlocked
      $src = Get-BackupDir ([string]$r.query['kind']) ([string]$r.query['name'])
      $to = Join-Path $exportDir ([string]$r.query['name']); if (Test-Path -LiteralPath $to) { Remove-Item -LiteralPath $to -Recurse -Force }
      foreach ($f in Get-ChildItem -LiteralPath $src -Recurse -File) {
        $rel = $f.FullName.Substring($src.Length + 1); if ($rel -eq 'keyinfo.json' -or $rel -eq 'complete.txt') { continue }
        $out = Join-Path $to (Get-PlainName $rel); New-Item -ItemType Directory -Force -Path (Split-Path $out) | Out-Null
        if ($f.Extension -eq '.enc') { [IO.File]::WriteAllBytes($out, [Vault]::Dec([IO.File]::ReadAllBytes($f.FullName), $script:dek)) } else { Copy-Item -LiteralPath $f.FullName -Destination $out }
      }
      $pool = Join-Path $to 'images'
      foreach ($n in @(([regex]'images/([0-9a-f]{16,64}\.(jpg|png|webp|gif))').Matches($utf8.GetString((Get-BackupFile ([string]$r.query['kind']) ([string]$r.query['name']) 'backup.json'))) | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)) {
        $out = Join-Path $pool $n; if (-not (Test-Path -LiteralPath $out)) { New-Item -ItemType Directory -Force -Path $pool | Out-Null; try { [IO.File]::WriteAllBytes($out, (Read-DataFile (Join-Path $poolDir $n))) } catch { } }
      }
      Send-Text $stream 200 (Out-Json (@{ folder = $to })) 'application/json'
    }
    '/jobs' {
      if ($r.method -eq 'POST') { $id = Set-Job $r.body; Send-Text $stream 200 (Out-Json (@{ id = $id })) 'application/json'; return }
      Send-Text $stream 200 (Out-Json (@(Get-Jobs))) 'application/json'
    }
    '/visit' { Add-Visit $r.body; Send-Text $stream 200 'Noted' }
    '/visits' {
      $a = 0L; $b = [long]::MaxValue; [void][long]::TryParse([string]$r.query['from'], [ref]$a); $t = 0L; if ([long]::TryParse([string]$r.query['to'], [ref]$t) -and $t -gt 0) { $b = $t }
      $l = @(foreach ($x in (Invoke-Sql 'SELECT at, cid, via FROM visits WHERE at >= ? AND at < ? ORDER BY at' @($a, $b))) { , @($x[0], $x[1], $x[2]) })
      Send-Text $stream 200 (Out-Json (@{ list = $l })) 'application/json'
    }
    '/xero' {
      if ($r.method -eq 'POST') { Set-XeroConfig $r.body }
      Send-Text $stream 200 (Out-Json (Get-XeroStatus)) 'application/json'
    }
    '/xero/connect' {
      $u = Start-XeroConnect
      if ($env:TP_BR) { Start-Process $u }
      Send-Text $stream 200 (Out-Json (@{ url = $u })) 'application/json'
    }
    '/xero/sync' { Send-Text $stream 200 (Out-Json (@(Sync-Xero $r.body))) 'application/json' }
    '/custfile' {
      $path = Save-CustomerFile ([string]$r.query['id']) ([string]$r.query['name']) ([string]$r.query['f']) ([Convert]::FromBase64String($r.body))
      Send-Text $stream 200 (Out-Json (@{ path = $path.Substring($filesDir.Length + 1) })) 'application/json'
    }
    '/custfiles' {
      Assert-Unlocked
      $f = Get-CustomerFolder ([string]$r.query['id']) ([string]$r.query['name'])
      $l = @(Get-ChildItem -LiteralPath $f -File | Sort-Object LastWriteTime -Descending | ForEach-Object { @{ name = (Get-PlainName $_.Name); enc = ($_.Extension -eq '.enc'); size = $_.Length; at = [long]($_.LastWriteTimeUtc - [DateTime]'1970-01-01').TotalMilliseconds } })
      Send-Text $stream 200 (Out-Json (@{ folder = $f.Substring($filesDir.Length + 1); files = $l })) 'application/json'
    }
    '/smtp' {
      if ($r.method -eq 'POST') { Set-Smtp $r.body }
      $s = Get-Smtp; $o = @{ hasPass = [bool]$s['pass']; hasKey = [bool]$s['resendKey']; ready = [bool](Get-MailConfig) }
      foreach ($k in @('provider', 'host', 'port', 'security', 'user', 'from', 'fromName', 'replyTo')) { $o[$k] = [string]$s[$k] }
      if (-not $o['provider']) { $o['provider'] = 'smtp' }
      Send-Text $stream 200 (Out-Json ($o)) 'application/json'
    }
    '/mail' {
      $s = Get-MailConfig
      if (-not $s) { Send-Text $stream 409 'Email is not set up. An administrator can set it up in Settings.'; return }
      $pass = Get-SmtpPass $s; $d = $json.DeserializeObject($r.body)
      if ($d -is [System.Collections.Generic.Dictionary[string, object]]) { $d = @($d) }
      $ids = @(foreach ($m in $d) { Add-Mail $m $s $pass })
      Send-Text $stream 200 (Out-Json (@{ ids = $ids })) 'application/json'
    }
    '/mailstate' {
      $o = @(foreach ($i in ([string]$r.query['ids']).Split(',')) { $n = 0L; if ([long]::TryParse($i, [ref]$n)) { $j = [Mailer]::Get($n); if ($j) { @{ id = $j.Id; state = $j.State; error = $j.Error; to = $j.To } } } })
      Send-Text $stream 200 (Out-Json ($o)) 'application/json'
    }
    '/audit' {
      if ($r.method -eq 'POST') {
        $d = $json.DeserializeObject($r.body); if ($d -is [System.Collections.Generic.Dictionary[string, object]]) { $d = @($d) }
        foreach ($e in $d) { Add-Audit $e }
        Send-Text $stream 200 'Logged'; return
      }
      $w = @(); $a = @()
      $q = [string]$r.query['q']; if ($q) { $w += '(user_name LIKE ? OR action LIKE ? OR target LIKE ? OR summary LIKE ? OR detail LIKE ? OR auth_by LIKE ?)'; 1..6 | ForEach-Object { $a += ('%' + $q + '%') } }
      $c = [string]$r.query['cat']; if ($c) { $w += 'category = ?'; $a += $c }
      $u = [string]$r.query['user']; if ($u) { $w += '(user_id = ? OR user_name = ?)'; $a += $u; $a += $u }
      $t = 0L; if ([long]::TryParse([string]$r.query['from'], [ref]$t) -and $t -gt 0) { $w += 'at >= ?'; $a += $t }
      $t = 0L; if ([long]::TryParse([string]$r.query['to'], [ref]$t) -and $t -gt 0) { $w += 'at < ?'; $a += $t }
      $lim = 500; [void][int]::TryParse([string]$r.query['limit'], [ref]$lim); if ($lim -eq 0) { $lim = 100000000 } else { $lim = [Math]::Min([Math]::Max($lim, 1), 5000) }
      $cols = @($auditCols); if ($r.query['full']) { $cols += @('prev', 'hash') }
      $sql = 'SELECT id, at, ' + ($cols -join ', ') + ' FROM audit' + $(if ($w.Count) { ' WHERE ' + ($w -join ' AND ') } else { '' }) + ' ORDER BY id DESC LIMIT ' + $lim
      $rows = @(foreach ($x in (Invoke-Sql $sql $a)) { $o = @{ id = $x[0]; at = $x[1] }; for ($i = 0; $i -lt $cols.Count; $i++) { $o[$cols[$i]] = $x[$i + 2] }; $o })
      Send-Text $stream 200 (Out-Json ($rows)) 'application/json'
    }
    '/auditcheck' { Send-Text $stream 200 (Out-Json ((Test-AuditChain))) 'application/json' }
    '/display' {
      # Opens the customer display window, on the chosen monitor when one is set.
      if (-not $env:TP_BR) { Send-Text $stream 409 'No browser to open'; return }
      $da = ($env:TP_ARGS -replace '--(kiosk|start-fullscreen)', '')
      $x = 0; $y = 0; $w = 0; $hh = 0
      if ([int]::TryParse([string]$r.query['x'], [ref]$x) -and [int]::TryParse([string]$r.query['y'], [ref]$y) -and [int]::TryParse([string]$r.query['w'], [ref]$w) -and [int]::TryParse([string]$r.query['h'], [ref]$hh) -and $w -gt 0) {
        $da = $da + ' --window-position=' + $x + ',' + $y + ' --window-size=' + $w + ',' + $hh
      }
      if ([WinWin]::Place('Touch POS customer display', $x, $y, $w, $hh) -gt 0) { Send-Text $stream 200 'Shown'; return }
      if (((Get-NowMs) - $script:dispStarted) -lt 10000) { Send-Text $stream 200 'Opening'; return }
      $script:dispStarted = Get-NowMs
      Start-Process -FilePath $env:TP_BR -ArgumentList ('--app="' + $env:TP_URL + '?k=' + $key + '#display=follow" ' + $da)
      Send-Text $stream 200 'Opened'
    }
    '/quit' { Send-Text $stream 200 'Bye'; $script:running = $false }
    default { Send-Text $stream 404 'Not found' }
  }
}

foreach ($d in @($poolDir, $importDir, $exportDir)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
$script:dispStarted = 0
Initialize-Sec
Sync-CustomerFolders
Open-Window $true
$script:running = $true
while ($script:running) {
  if (-not $listener.Pending()) { Invoke-JobTick; Start-Sleep -Milliseconds 15; continue }
  $client = $listener.AcceptTcpClient()
  try {
    $stream = $client.GetStream()
    $stream.ReadTimeout = 15000
    $r = Read-Request $stream
    if ($r) {
      try { Invoke-Request $stream $r }
      catch { Write-Log ('Request ' + $r.path + ' failed: ' + $_.Exception.Message); try { Send-Text $stream 500 $_.Exception.Message } catch { } }
    }
  } catch { } finally { $client.Close() }
}
$listener.Stop()
Write-Log 'Helper stopped'
