# Touch POS helper: keeps the data in a SQLite database and downloads customer pictures.
# Started hidden by Start-TouchPOS.cmd. It listens on 127.0.0.1 only and needs the key from helper.key.
# Uses winsqlite3.dll, the SQLite engine built into Windows 10 and 11, so nothing extra is installed.
# It opens the Touch POS window itself once the database is ready (settings come from TP_* variables).
$ErrorActionPreference = 'Stop'
$port = 47615
if ($env:TP_PORT) { $port = [int]$env:TP_PORT }  # only for testing; the app always uses 47615
$helperVersion = '1.7.0'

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
  # 1.7.0: email sending on its own thread, so a slow mail server never holds up the till.
  Add-Type -AssemblyName System.Security
  Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Mail;
using System.Threading;
public static class Mailer {
  public class Job { public long Id; public string Host = ""; public int Port = 587; public bool Ssl = true; public string User = ""; public string Pass = ""; public string From = ""; public string FromName = ""; public string To = ""; public string Subject = ""; public string Text = ""; public string Html = ""; public string Batch = ""; public List<string> AttNames = new List<string>(); public List<byte[]> AttData = new List<byte[]>(); public string State = "queued"; public string Error = ""; public long Done; }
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
  static void Run() {
    try { ServicePointManager.SecurityProtocol |= (SecurityProtocolType)3072; } catch { }
    while (true) {
      Job j;
      lock (L) { while (q.Count == 0) Monitor.Wait(L); j = q.Dequeue(); j.State = "sending"; }
      try {
        using (MailMessage m = new MailMessage()) {
          m.From = new MailAddress(j.From, j.FromName);
          m.To.Add(j.To);
          m.Subject = j.Subject;
          if (j.Html.Length > 0) {
            m.Body = j.Text;
            m.AlternateViews.Add(AlternateView.CreateAlternateViewFromString(j.Html, null, "text/html"));
          } else m.Body = j.Text;
          for (int i = 0; i < j.AttNames.Count; i++) m.Attachments.Add(new Attachment(new MemoryStream(j.AttData[i]), j.AttNames[i], "application/pdf"));
          using (SmtpClient c = new SmtpClient(j.Host, j.Port)) {
            c.EnableSsl = j.Ssl; c.Timeout = 30000;
            if (j.User.Length > 0) c.Credentials = new NetworkCredential(j.User, j.Pass);
            c.Send(m);
          }
        }
        j.State = "sent";
      } catch (Exception e) {
        Exception x = e; while (x.InnerException != null) x = x.InnerException;
        j.State = "failed"; j.Error = e.Message + (x != e ? " (" + x.Message + ")" : "");
      }
      j.Pass = ""; j.AttData.Clear(); j.Done = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1)).TotalMilliseconds;
      if (j.Batch.Length > 0) Thread.Sleep(1200);  // bulk mail goes out gently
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
    if ($blob -and $blob.Length) { [IO.File]::WriteAllBytes((Join-Path $f ('profile' + $ext)), $blob) }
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
  [IO.File]::WriteAllBytes($path, $bytes)
  return $path
}

# Backups. Automatic: a copy of the database (it holds every table, picture and tag) after changes, newest kept.
# Full: the database, every product and customer picture as files, and all customer folders.
function Copy-Database([string]$to) {
  [void](Invoke-Sql 'PRAGMA wal_checkpoint(TRUNCATE)' @())
  [IO.File]::Copy($dbFile, $to, $true)
}
function New-Backup([string]$kind, [int]$keep) {
  $stamp = (Get-Date).ToString('yyyy-MM-dd HHmmss')
  try {
    if ($kind -eq 'full') {
      $dir = Join-Path $fullDir $stamp; $i = 2; while (Test-Path -LiteralPath $dir) { $dir = (Join-Path $fullDir $stamp) + ' ' + $i; $i++ }
      New-Item -ItemType Directory -Force -Path $dir | Out-Null
      Copy-Database (Join-Path $dir 'touchpos.db')
      $pm = Join-Path $dir 'Pictures\Products'; $cm = Join-Path $dir 'Pictures\Customers'
      New-Item -ItemType Directory -Force -Path $pm, $cm | Out-Null
      $pr = Invoke-Sql 'SELECT v FROM kv WHERE k = ?' @('p')
      if ($pr.Count) {
        foreach ($p in @($json.DeserializeObject([string]$pr[0][0]))) {
          $img = [string]$p['img']
          if ($img -match '^data:image/(\w+);base64,(.+)$') {
            $ext = $Matches[1]; if ($ext -eq 'jpeg') { $ext = 'jpg' }
            try { [IO.File]::WriteAllBytes((Join-Path $pm ((Get-SafeName ([string]$p['name'])) + ' (' + (Get-SafeName ([string]$p['id'])) + ').' + $ext)), [Convert]::FromBase64String($Matches[2])) } catch { }
          }
        }
      }
      foreach ($r in (Invoke-Sql 'SELECT id, name, photo, photo_type FROM customers WHERE photo IS NOT NULL' @())) {
        $ext = 'jpg'; if ([string]$r[3] -match 'png') { $ext = 'png' }
        try { [IO.File]::WriteAllBytes((Join-Path $cm ((Get-SafeName ([string]$r[1])) + ' (' + (Get-SafeName ([string]$r[0])) + ').' + $ext)), $r[2]) } catch { }
      }
      Copy-Item -LiteralPath $custDir -Destination (Join-Path $dir 'Customer folders') -Recurse -Force
      $script:backupState = @{ at = (Get-NowMs); file = $dir; error = '' }
      Write-Log ('Full backup saved: ' + $dir)
      return $dir
    }
    $f = Join-Path $autoDir ('touchpos ' + $stamp + '.db'); $i = 2
    while (Test-Path -LiteralPath $f) { $f = Join-Path $autoDir ('touchpos ' + $stamp + ' ' + $i + '.db'); $i++ }
    Copy-Database $f
    if ($keep -lt 1) { $keep = 30 }
    Get-ChildItem -LiteralPath $autoDir -Filter '*.db' -File | Sort-Object LastWriteTime -Descending | Select-Object -Skip $keep | Remove-Item -Force -ErrorAction SilentlyContinue
    $script:backupState = @{ at = (Get-NowMs); file = $f; error = '' }
    return $f
  } catch {
    $script:backupState = @{ at = (Get-NowMs); file = ''; error = $_.Exception.Message }
    Write-Log ('Backup failed: ' + $_.Exception.Message)
    throw
  }
}
function Get-Backups {
  $o = @()
  foreach ($f in Get-ChildItem -LiteralPath $autoDir -Filter '*.db' -File -ErrorAction SilentlyContinue) { $o += @{ name = $f.Name; kind = 'auto'; at = [long]($f.LastWriteTimeUtc - [DateTime]'1970-01-01').TotalMilliseconds; size = $f.Length } }
  foreach ($d in Get-ChildItem -LiteralPath $fullDir -Directory -ErrorAction SilentlyContinue) { if (Test-Path -LiteralPath (Join-Path $d.FullName 'touchpos.db')) { $o += @{ name = $d.Name; kind = 'full'; at = [long]($d.CreationTimeUtc - [DateTime]'1970-01-01').TotalMilliseconds; size = (Get-Item -LiteralPath (Join-Path $d.FullName 'touchpos.db')).Length } } }
  return @($o | Sort-Object { $_.at } -Descending)
}
function Restore-Backup([string]$kind, [string]$name) {
  if ($name -notmatch '^[\w .()-]+$') { throw 'Unknown backup' }
  if ($kind -eq 'full') { $src = Join-Path (Join-Path $fullDir $name) 'touchpos.db' } else { $src = Join-Path $autoDir $name }
  if (-not (Test-Path -LiteralPath $src)) { throw 'That backup no longer exists' }
  $safety = New-Backup 'auto' 1000
  [void](Invoke-Sql 'ATTACH DATABASE ? AS b' @($src))
  try {
    $mine = @(foreach ($x in (Invoke-Sql 'PRAGMA main.table_info(customers)' @())) { [string]$x[1] })
    $theirs = @(foreach ($x in (Invoke-Sql 'PRAGMA b.table_info(customers)' @())) { [string]$x[1] })
    $cols = ($mine | Where-Object { $theirs -contains $_ }) -join ', '
    [void](Invoke-Sql 'BEGIN' @())
    try {
      [void](Invoke-Sql 'DELETE FROM main.kv' @())
      [void](Invoke-Sql 'INSERT INTO main.kv (k, v) SELECT k, v FROM b.kv' @())
      [void](Invoke-Sql 'DELETE FROM main.customers' @())
      [void](Invoke-Sql ('INSERT INTO main.customers (' + $cols + ') SELECT ' + $cols + ' FROM b.customers') @())
      [void](Invoke-Sql 'COMMIT' @())
    } catch { try { [void](Invoke-Sql 'ROLLBACK' @()) } catch { }; throw }
  } finally { [void](Invoke-Sql 'DETACH DATABASE b' @()) }
  if ($kind -eq 'full') {
    $cf = Join-Path (Join-Path $fullDir $name) 'Customer folders'
    if (Test-Path -LiteralPath $cf) { Get-ChildItem -LiteralPath $cf | ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $custDir -Recurse -Force } }
  }
  Sync-CustomerFolders
  Write-Log ('Restored ' + $kind + ' backup ' + $name + ' (the data before it was saved as ' + (Split-Path $safety -Leaf) + ')')
  return (Split-Path $safety -Leaf)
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
  foreach ($k in @('host', 'port', 'security', 'user', 'from', 'fromName')) { if ($n.ContainsKey($k)) { $o[$k] = [string]$n[$k] } }
  if ($n['pass']) { $o['pass'] = [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($utf8.GetBytes([string]$n['pass']), $null, 'LocalMachine')) }
  if ($n['clearPass']) { $o['pass'] = '' }
  [IO.File]::WriteAllText($smtpFile, $json.Serialize($o))
}
function Add-Mail($m, $s, [string]$pass) {
  $j = New-Object Mailer+Job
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
    '/backup' {
      $keep = 30; [void][int]::TryParse([string]$r.query['keep'], [ref]$keep)
      $f = New-Backup ([string]$r.query['kind']) $keep
      Send-Text $stream 200 (Out-Json (@{ file = (Split-Path $f -Leaf); at = $script:backupState.at })) 'application/json'
    }
    '/backups' { Send-Text $stream 200 (Out-Json (@{ list = @(Get-Backups); last = $script:backupState; folder = $filesDir })) 'application/json' }
    '/restore' {
      $s = Restore-Backup ([string]$r.query['kind']) ([string]$r.query['name'])
      Send-Text $stream 200 (Out-Json (@{ safety = $s })) 'application/json'
    }
    '/custfile' {
      $path = Save-CustomerFile ([string]$r.query['id']) ([string]$r.query['name']) ([string]$r.query['f']) ([Convert]::FromBase64String($r.body))
      Send-Text $stream 200 (Out-Json (@{ path = $path.Substring($filesDir.Length + 1) })) 'application/json'
    }
    '/custfiles' {
      $f = Get-CustomerFolder ([string]$r.query['id']) ([string]$r.query['name'])
      $l = @(Get-ChildItem -LiteralPath $f -File | Sort-Object LastWriteTime -Descending | ForEach-Object { @{ name = $_.Name; size = $_.Length; at = [long]($_.LastWriteTimeUtc - [DateTime]'1970-01-01').TotalMilliseconds } })
      Send-Text $stream 200 (Out-Json (@{ folder = $f.Substring($filesDir.Length + 1); files = $l })) 'application/json'
    }
    '/smtp' {
      if ($r.method -eq 'POST') { Set-Smtp $r.body }
      $s = Get-Smtp; $o = @{ hasPass = [bool]$s['pass'] }
      foreach ($k in @('host', 'port', 'security', 'user', 'from', 'fromName')) { $o[$k] = [string]$s[$k] }
      Send-Text $stream 200 (Out-Json ($o)) 'application/json'
    }
    '/mail' {
      $s = Get-Smtp
      if (-not $s['host'] -or -not $s['from']) { Send-Text $stream 409 'Email is not set up. An administrator can set it up in Settings.'; return }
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
      $lim = 500; [void][int]::TryParse([string]$r.query['limit'], [ref]$lim); $lim = [Math]::Min([Math]::Max($lim, 1), 5000)
      $sql = 'SELECT id, at, ' + ($auditCols -join ', ') + ' FROM audit' + $(if ($w.Count) { ' WHERE ' + ($w -join ' AND ') } else { '' }) + ' ORDER BY id DESC LIMIT ' + $lim
      $rows = @(foreach ($x in (Invoke-Sql $sql $a)) { $o = @{ id = $x[0]; at = $x[1] }; for ($i = 0; $i -lt $auditCols.Count; $i++) { $o[$auditCols[$i]] = $x[$i + 2] }; $o })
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
      Start-Process -FilePath $env:TP_BR -ArgumentList ('--app="' + $env:TP_URL + '?k=' + $key + '#display=follow" ' + $da)
      Send-Text $stream 200 'Opened'
    }
    '/quit' { Send-Text $stream 200 'Bye'; $script:running = $false }
    default { Send-Text $stream 404 'Not found' }
  }
}

Sync-CustomerFolders
Open-Window $true
$script:running = $true
while ($script:running) {
  if (-not $listener.Pending()) { Start-Sleep -Milliseconds 15; continue }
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
