param(
    [string]$RunProfile = ""
)

& {
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic

if (-not ([System.Management.Automation.PSTypeName]'DataTransferTool.TransferEventStore').Type) {
    $csharpCode = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

namespace DataTransferTool {
    public struct TransferEvent {
        public string Time;
        public string Status;
        public string File;
        public long SizeBytes;
        public string SizeHuman;
        public string Speed;
        public string Reason;
    }

    public class TransferEventStore {
        private readonly TransferEvent[] _ring;
        private readonly int _capacity;
        private int _head;
        private int _count;
        private readonly List<TransferEvent> _failures;
        private readonly int _maxFailures;
        private readonly HashSet<string> _failedPathSet;
        private readonly int _maxFailedPaths;
        private StreamWriter _csvWriter;
        private StreamWriter _rawWriter;
        private StreamWriter _failedPathWriter;
        private int _pendingWrites;

        public long CopiedCount;
        public long SkippedCount;
        public long FailedCount;
        public long WarningCount;
        public long TotalBytesCopied;
        public long TotalEvents;
        public bool Dirty;

        public TransferEventStore(int ringCapacity, int maxFailures) {
            _capacity = ringCapacity > 100 ? ringCapacity : 5000;
            _maxFailures = maxFailures > 100 ? maxFailures : 10000;
            _maxFailedPaths = 50000;
            _ring = new TransferEvent[_capacity];
            _failures = new List<TransferEvent>();
            _failedPathSet = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            Reset();
        }

        public void Reset() {
            CloseStreams();
            _head = 0;
            _count = 0;
            _failures.Clear();
            _failedPathSet.Clear();
            CopiedCount = 0;
            SkippedCount = 0;
            FailedCount = 0;
            WarningCount = 0;
            TotalBytesCopied = 0;
            TotalEvents = 0;
            _pendingWrites = 0;
            Dirty = true;
        }

        public void OpenStreams(string csvPath, string rawLogPath, string failedListPath, bool append) {
            CloseStreams();
            var utf8NoBom = new UTF8Encoding(false);
            if (!string.IsNullOrEmpty(csvPath)) {
                string dir = Path.GetDirectoryName(csvPath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);
                bool writeHeader = !append || !File.Exists(csvPath) || (new FileInfo(csvPath).Length == 0);
                var csvFs = new FileStream(csvPath, append ? FileMode.Append : FileMode.Create, FileAccess.Write, FileShare.ReadWrite);
                _csvWriter = new StreamWriter(csvFs, utf8NoBom, 65536);
                if (writeHeader) {
                    _csvWriter.WriteLine("Timestamp,Status,File,SizeBytes,SizeHuman,Speed,Reason");
                }
            }
            if (!string.IsNullOrEmpty(rawLogPath)) {
                string dir = Path.GetDirectoryName(rawLogPath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);
                var rawFs = new FileStream(rawLogPath, append ? FileMode.Append : FileMode.Create, FileAccess.Write, FileShare.ReadWrite);
                _rawWriter = new StreamWriter(rawFs, utf8NoBom, 65536);
            }
            if (!string.IsNullOrEmpty(failedListPath)) {
                string dir = Path.GetDirectoryName(failedListPath);
                if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir)) Directory.CreateDirectory(dir);
                var failFs = new FileStream(failedListPath, append ? FileMode.Append : FileMode.Create, FileAccess.Write, FileShare.ReadWrite);
                _failedPathWriter = new StreamWriter(failFs, utf8NoBom, 16384);
            }
        }

        public void WriteRawLine(string line) {
            if (_rawWriter != null && line != null) {
                _rawWriter.WriteLine(line);
                _pendingWrites++;
                if (_pendingWrites >= 200) {
                    FlushStreams();
                }
            }
        }

        public void FlushStreams() {
            try { if (_csvWriter != null) _csvWriter.Flush(); } catch { }
            try { if (_rawWriter != null) _rawWriter.Flush(); } catch { }
            try { if (_failedPathWriter != null) _failedPathWriter.Flush(); } catch { }
            _pendingWrites = 0;
        }

        public void CloseStreams() {
            FlushStreams();
            try { if (_csvWriter != null) { _csvWriter.Dispose(); _csvWriter = null; } } catch { }
            try { if (_rawWriter != null) { _rawWriter.Dispose(); _rawWriter = null; } } catch { }
            try { if (_failedPathWriter != null) { _failedPathWriter.Dispose(); _failedPathWriter = null; } } catch { }
        }

        public void AddEvent(string time, string status, string file, long sizeBytes, string speed, string reason, string relPathForRetry) {
            TransferEvent ev;
            ev.Time = time ?? "";
            ev.Status = status ?? "INFO";
            ev.File = file ?? "";
            ev.SizeBytes = sizeBytes >= 0 ? sizeBytes : 0;
            ev.SizeHuman = sizeBytes > 0 ? FormatBytes(sizeBytes) : "";
            ev.Speed = speed ?? "";
            ev.Reason = reason ?? "";

            if (_count < _capacity) {
                int idx = (_head + _count) % _capacity;
                _ring[idx] = ev;
                _count++;
            } else {
                _ring[_head] = ev;
                _head = (_head + 1) % _capacity;
            }

            TotalEvents++;
            if (ev.Status == "COPIED") {
                CopiedCount++;
                if (ev.SizeBytes > 0) TotalBytesCopied += ev.SizeBytes;
            } else if (ev.Status == "SKIPPED") {
                SkippedCount++;
            } else if (ev.Status == "FAILED") {
                FailedCount++;
                if (_failures.Count < _maxFailures) _failures.Add(ev);
                if (!string.IsNullOrEmpty(relPathForRetry) && _failedPathSet.Count < _maxFailedPaths) {
                    string entryKey = IsDirectoryFailureReason(ev.Reason) ? ("DIR:" + relPathForRetry) : relPathForRetry;
                    if (_failedPathSet.Add(entryKey) && _failedPathWriter != null) {
                        _failedPathWriter.WriteLine(entryKey);
                    }
                }
            } else if (ev.Status == "WARNING") {
                WarningCount++;
                if (_failures.Count < _maxFailures) _failures.Add(ev);
            }

            if (_csvWriter != null) {
                _csvWriter.Write(CsvEscape(ev.Time)); _csvWriter.Write(',');
                _csvWriter.Write(CsvEscape(ev.Status)); _csvWriter.Write(',');
                _csvWriter.Write(CsvEscape(ev.File)); _csvWriter.Write(',');
                _csvWriter.Write(ev.SizeBytes); _csvWriter.Write(',');
                _csvWriter.Write(CsvEscape(ev.SizeHuman)); _csvWriter.Write(',');
                _csvWriter.Write(CsvEscape(ev.Speed)); _csvWriter.Write(',');
                _csvWriter.WriteLine(CsvEscape(ev.Reason));
                _pendingWrites++;
                if (_pendingWrites >= 200) FlushStreams();
            }
            Dirty = true;
        }

        public List<TransferEvent> BuildFilteredView(bool showCopied, bool showSkipped, bool showFailed, string search) {
            var list = new List<TransferEvent>(_count);
            bool hasSearch = !string.IsNullOrEmpty(search);
            string q = hasSearch ? search.ToLowerInvariant() : "";

            if (showFailed && !showCopied && !showSkipped) {
                for (int i = 0; i < _failures.Count; i++) {
                    var ev = _failures[i];
                    if (!hasSearch || MatchesSearch(ev, q)) list.Add(ev);
                }
                return list;
            }

            for (int i = 0; i < _count; i++) {
                var ev = _ring[(_head + i) % _capacity];
                bool ok = (ev.Status == "COPIED" && showCopied) ||
                          (ev.Status == "SKIPPED" && showSkipped) ||
                          ((ev.Status == "FAILED" || ev.Status == "WARNING") && showFailed);
                if (!ok) continue;
                if (hasSearch && !MatchesSearch(ev, q)) continue;
                list.Add(ev);
            }
            return list;
        }

        public List<TransferEvent> GetFailures() {
            return new List<TransferEvent>(_failures);
        }

        public List<TransferEvent> GetRecentSample(int maxRows) {
            int take = _count < maxRows ? _count : maxRows;
            var list = new List<TransferEvent>(take);
            int start = _count - take;
            for (int i = start; i < _count; i++) {
                list.Add(_ring[(_head + i) % _capacity]);
            }
            return list;
        }

        private static void AppendJsString(StringBuilder sb, string s) {
            sb.Append('"');
            if (!string.IsNullOrEmpty(s)) {
                for (int i = 0; i < s.Length; i++) {
                    char c = s[i];
                    if (c == '\\') sb.Append("\\\\");
                    else if (c == '"') sb.Append("\\\"");
                    else if (c == '\r') sb.Append("\\r");
                    else if (c == '\n') sb.Append("\\n");
                    else if (c == '\t') sb.Append("\\t");
                    else if (c == '<') sb.Append("\\u003c");
                    else if (c == '>') sb.Append("\\u003e");
                    else if (c < 32) sb.Append(' ');
                    else sb.Append(c);
                }
            }
            sb.Append('"');
        }

        private static bool HasAtLeastSixCommas(string line) {
            int commas = 0;
            for (int i = 0; i < line.Length; i++) {
                if (line[i] == ',') {
                    commas++;
                    if (commas >= 6) return true;
                }
            }
            return false;
        }

        private static void WriteJsRow(StringBuilder rowSb, TextWriter writer, string c0, string c1, string c2, string c4, string c5, string c6, ref bool first, out int charsWritten) {
            rowSb.Length = 0;
            if (!first) rowSb.Append(',');
            first = false;
            rowSb.Append('[');
            AppendJsString(rowSb, c0); rowSb.Append(',');
            AppendJsString(rowSb, c1); rowSb.Append(',');
            AppendJsString(rowSb, c2); rowSb.Append(',');
            AppendJsString(rowSb, c4); rowSb.Append(',');
            AppendJsString(rowSb, c5); rowSb.Append(',');
            AppendJsString(rowSb, c6);
            rowSb.Append(']');
            charsWritten = rowSb.Length;
            writer.Write(rowSb.ToString());
        }

        public class HtmlPayloadExportJob {
            public volatile bool Done;
            private long _scannedRows;
            public long TotalRows;
            public long EmbeddedRows;
            public bool Truncated;
            public string ReadWarning;
            public string FatalError;
            public List<TransferEvent> Failures;

            public long ScannedRows {
                get { return System.Threading.Interlocked.Read(ref _scannedRows); }
            }

            internal void SetScannedRows(long val) {
                System.Threading.Interlocked.Exchange(ref _scannedRows, val);
            }
        }

        public HtmlPayloadExportJob StartHtmlPayloadExport(
            string csvPath,
            string payloadTempPath,
            int maxSampleRows,
            int maxFailures,
            long maxPayloadBytes) {
            var job = new HtmlPayloadExportJob();
            job.ReadWarning = "";
            job.FatalError = "";
            job.Failures = new List<TransferEvent>();
            System.Threading.ThreadPool.QueueUserWorkItem(delegate {
                try {
                    long tot, emb;
                    bool trunc;
                    string warn;
                    List<TransferEvent> fails;
                    WriteHtmlDataPayloadToFileInternal(csvPath, payloadTempPath, maxSampleRows, maxFailures, maxPayloadBytes, job, out tot, out emb, out trunc, out warn, out fails);
                    job.TotalRows = tot;
                    job.EmbeddedRows = emb;
                    job.Truncated = trunc;
                    job.ReadWarning = warn ?? "";
                    job.Failures = fails ?? new List<TransferEvent>();
                } catch (Exception ex) {
                    job.FatalError = ex.Message;
                } finally {
                    job.Done = true;
                }
            });
            return job;
        }

        public bool WriteHtmlDataPayloadToFile(
            string csvPath,
            string payloadTempPath,
            int maxSampleRows,
            int maxFailures,
            long maxPayloadBytes,
            out long totalRows,
            out long embeddedRows,
            out bool truncated,
            out string readWarning,
            out List<TransferEvent> failuresOut) {
            return WriteHtmlDataPayloadToFileInternal(csvPath, payloadTempPath, maxSampleRows, maxFailures, maxPayloadBytes, null, out totalRows, out embeddedRows, out truncated, out readWarning, out failuresOut);
        }

        private bool WriteHtmlDataPayloadToFileInternal(
            string csvPath,
            string payloadTempPath,
            int maxSampleRows,
            int maxFailures,
            long maxPayloadBytes,
            HtmlPayloadExportJob progressJob,
            out long totalRows,
            out long embeddedRows,
            out bool truncated,
            out string readWarning,
            out List<TransferEvent> failuresOut) {
            totalRows = 0;
            embeddedRows = 0;
            truncated = false;
            readWarning = "";
            failuresOut = new List<TransferEvent>();

            if (maxSampleRows <= 0) maxSampleRows = 25000;
            if (maxFailures <= 0) maxFailures = 2000;
            if (maxPayloadBytes <= 0) maxPayloadBytes = 16L * 1024L * 1024L;
            long maxSampleBytes = (maxPayloadBytes * 3L) / 4L;
            long maxFailureBytes = maxPayloadBytes - maxSampleBytes;

            long sampleWritten = 0;
            long sampleBytes = 0;
            long failureBytes = 0;
            bool first = true;
            var rowSb = new StringBuilder(512);
            var utf8NoBom = new UTF8Encoding(false);

            using (var outFs = new FileStream(payloadTempPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536))
            using (var writer = new StreamWriter(outFs, utf8NoBom, 65536)) {
                if (!string.IsNullOrEmpty(csvPath) && File.Exists(csvPath)) {
                    try {
                        using (var fs = new FileStream(csvPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 65536))
                        using (var sr = new StreamReader(fs, Encoding.UTF8, true, 65536)) {
                            string header = sr.ReadLine();
                            string line;
                            while ((line = sr.ReadLine()) != null) {
                                if (line.Length == 0 || string.IsNullOrWhiteSpace(line)) continue;

                                bool sampleFull = (sampleWritten >= maxSampleRows || sampleBytes >= maxSampleBytes);
                                if (sampleFull) {
                                    if (!HasAtLeastSixCommas(line)) continue;
                                    totalRows++;
                                    if (progressJob != null && (totalRows & 8191L) == 0) progressJob.SetScannedRows(totalRows);
                                    truncated = true;
                                    bool maybeFail = line.IndexOf(",FAILED,", StringComparison.OrdinalIgnoreCase) >= 0 ||
                                                     line.IndexOf(",WARNING,", StringComparison.OrdinalIgnoreCase) >= 0;
                                    if (!maybeFail) continue;
                                    string[] fCols = ParseCsvLine(line);
                                    if (fCols.Length < 7) continue;
                                    string fStatus = fCols[1];
                                    if (fStatus == "FAILED" || fStatus == "WARNING") {
                                        if (failuresOut.Count < maxFailures) {
                                            failuresOut.Add(new TransferEvent { Time = fCols[0], Status = fStatus, File = fCols[2], SizeHuman = fCols[4], Speed = fCols[5], Reason = fCols[6] });
                                        }
                                        if (failureBytes < maxFailureBytes && embeddedRows < (maxSampleRows + maxFailures)) {
                                            int cw;
                                            WriteJsRow(rowSb, writer, fCols[0], fStatus, fCols[2], fCols[4], fCols[5], fCols[6], ref first, out cw);
                                            failureBytes += cw;
                                            embeddedRows++;
                                        }
                                    }
                                    continue;
                                }

                                string[] cols = ParseCsvLine(line);
                                if (cols.Length < 7) continue;
                                totalRows++;
                                if (progressJob != null && (totalRows & 8191L) == 0) progressJob.SetScannedRows(totalRows);
                                string st = cols[1];
                                bool isFail = (st == "FAILED" || st == "WARNING");
                                if (isFail) {
                                    if (failuresOut.Count < maxFailures) {
                                        failuresOut.Add(new TransferEvent { Time = cols[0], Status = st, File = cols[2], SizeHuman = cols[4], Speed = cols[5], Reason = cols[6] });
                                    }
                                    if (failureBytes < maxFailureBytes) {
                                        int cw;
                                        WriteJsRow(rowSb, writer, cols[0], st, cols[2], cols[4], cols[5], cols[6], ref first, out cw);
                                        failureBytes += cw;
                                        embeddedRows++;
                                    } else {
                                        truncated = true;
                                    }
                                } else {
                                    int cw;
                                    WriteJsRow(rowSb, writer, cols[0], st, cols[2], cols[4], cols[5], cols[6], ref first, out cw);
                                    sampleBytes += cw;
                                    sampleWritten++;
                                    embeddedRows++;
                                }
                            }
                        }
                    } catch (OutOfMemoryException) {
                        truncated = true;
                        readWarning = "CSV event log exceeded available memory during report scan; showing collected events and Errors/Warnings only. See the linked CSV Event Log for full details.";
                    } catch (Exception ex) {
                        truncated = true;
                        readWarning = "Partial HTML report generated due to CSV read error: " + ex.Message;
                    }
                }

                if (totalRows == 0 && _count > 0) {
                    for (int i = 0; i < _count; i++) {
                        var ev = _ring[(_head + i) % _capacity];
                        totalRows++;
                        bool isFail = (ev.Status == "FAILED" || ev.Status == "WARNING");
                        if (isFail && failuresOut.Count < maxFailures) {
                            failuresOut.Add(ev);
                        }
                        if (sampleWritten >= maxSampleRows || (sampleBytes + failureBytes) >= maxPayloadBytes) {
                            truncated = true;
                            if (!isFail) continue;
                        }
                        int cw;
                        WriteJsRow(rowSb, writer, ev.Time, ev.Status, ev.File, ev.SizeHuman, ev.Speed, ev.Reason, ref first, out cw);
                        if (isFail) failureBytes += cw;
                        else { sampleBytes += cw; sampleWritten++; }
                        embeddedRows++;
                    }
                }
                if (progressJob != null) progressJob.SetScannedRows(totalRows);
                writer.Flush();
            }
            return true;
        }

        public string BuildHtmlDataPayload(string csvPath, out long totalRows, out List<TransferEvent> failuresOut) {
            long embeddedRows;
            bool truncated;
            string readWarning;
            string tmpPath = Path.Combine(Path.GetTempPath(), "dtt_payload_" + Guid.NewGuid().ToString("N") + ".tmp");
            try {
                WriteHtmlDataPayloadToFile(csvPath, tmpPath, 25000, 2000, 16L * 1024L * 1024L, out totalRows, out embeddedRows, out truncated, out readWarning, out failuresOut);
                return "[" + File.ReadAllText(tmpPath, Encoding.UTF8) + "]";
            } catch {
                totalRows = 0;
                failuresOut = new List<TransferEvent>();
                return "[]";
            } finally {
                try { if (File.Exists(tmpPath)) File.Delete(tmpPath); } catch {}
            }
        }

        public static int AsyncRequestId = 0;
        public static volatile int AsyncCompletedId = 0;
        public static TransferEventStore AsyncResultStore = null;
        public static string AsyncResultCacheKey = "";
        public static string AsyncResultProfileId = "";
        private static readonly object _asyncLock = new object();

        public static int StartAsyncCsvLoad(string csvPath, int maxRows, string profileId, string cacheKey) {
            int reqId = System.Threading.Interlocked.Increment(ref AsyncRequestId);
            System.Threading.ThreadPool.QueueUserWorkItem(delegate {
                try {
                    if (reqId != AsyncRequestId) return;
                    var st = new TransferEventStore(maxRows > 0 ? maxRows : 2500, 10000);
                    st.LoadFromCsv(csvPath, maxRows);
                    if (reqId != AsyncRequestId) return;
                    lock (_asyncLock) {
                        if (reqId == AsyncRequestId) {
                            AsyncResultStore = st;
                            AsyncResultCacheKey = cacheKey ?? "";
                            AsyncResultProfileId = profileId ?? "";
                            AsyncCompletedId = reqId;
                        }
                    }
                } catch {
                    lock (_asyncLock) {
                        if (reqId == AsyncRequestId) {
                            AsyncResultStore = new TransferEventStore(maxRows > 0 ? maxRows : 2500, 10000);
                            AsyncResultCacheKey = "";
                            AsyncResultProfileId = profileId ?? "";
                            AsyncCompletedId = reqId;
                        }
                    }
                }
            });
            return reqId;
        }

        private static bool IsDirectoryFailureReason(string reason) {
            if (string.IsNullOrEmpty(reason)) return false;
            return reason.IndexOf("failed to open directory", StringComparison.OrdinalIgnoreCase) >= 0 ||
                   reason.IndexOf("is a directory not a file", StringComparison.OrdinalIgnoreCase) >= 0;
        }

        private static long FastExtractCsvSizeBytes(string line) {
            int commas = 0;
            bool inQuotes = false;
            int start = -1;
            for (int i = 0; i < line.Length; i++) {
                char c = line[i];
                if (inQuotes) {
                    if (c == '"') {
                        if (i + 1 < line.Length && line[i + 1] == '"') i++;
                        else inQuotes = false;
                    }
                } else {
                    if (c == '"') inQuotes = true;
                    else if (c == ',') {
                        commas++;
                        if (commas == 3) start = i + 1;
                        else if (commas == 4 && start >= 0) {
                            long val = 0;
                            long.TryParse(line.Substring(start, i - start), out val);
                            return val;
                        }
                    }
                }
            }
            return 0;
        }

        public int LoadFromCsv(string csvPath, int maxRows) {
            Reset();
            if (string.IsNullOrEmpty(csvPath) || !File.Exists(csvPath)) return 0;
            int loaded = 0;
            int cap = maxRows > 0 ? maxRows : _capacity;
            using (var fs = new FileStream(csvPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var sr = new StreamReader(fs, Encoding.UTF8, true, 65536)) {
                string header = sr.ReadLine();
                string line;
                while ((line = sr.ReadLine()) != null) {
                    if (line.Length == 0) continue;
                    if (loaded < cap) {
                        string[] cols = ParseCsvLine(line);
                        if (cols.Length < 7) continue;
                        long sz = 0;
                        long.TryParse(cols[3], out sz);
                        AddEvent(cols[0], cols[1], cols[2], sz, cols[5], cols[6], null);
                        loaded++;
                    } else {
                        // Fast zero-allocation scan once ring buffer is full: only full-parse FAILED/WARNING rows
                        if (line.IndexOf(",FAILED,", StringComparison.OrdinalIgnoreCase) >= 0 ||
                            line.IndexOf(",WARNING,", StringComparison.OrdinalIgnoreCase) >= 0) {
                            string[] cols = ParseCsvLine(line);
                            if (cols.Length >= 7) {
                                string st = cols[1];
                                if (string.Equals(st, "FAILED", StringComparison.OrdinalIgnoreCase)) {
                                    TotalEvents++;
                                    FailedCount++;
                                    if (_failures.Count < _maxFailures) {
                                        var fev = new TransferEvent { Time = cols[0], Status = "FAILED", File = cols[2], SizeBytes = 0, SizeHuman = "", Speed = cols[5], Reason = cols[6] };
                                        _failures.Add(fev);
                                    }
                                    continue;
                                } else if (string.Equals(st, "WARNING", StringComparison.OrdinalIgnoreCase)) {
                                    TotalEvents++;
                                    WarningCount++;
                                    if (_failures.Count < _maxFailures) {
                                        var wev = new TransferEvent { Time = cols[0], Status = "WARNING", File = cols[2], SizeBytes = 0, SizeHuman = "", Speed = cols[5], Reason = cols[6] };
                                        _failures.Add(wev);
                                    }
                                    continue;
                                }
                            }
                        }
                        if (line.IndexOf(",COPIED,", StringComparison.OrdinalIgnoreCase) >= 0) {
                            TotalEvents++;
                            CopiedCount++;
                            long sz = FastExtractCsvSizeBytes(line);
                            if (sz > 0) TotalBytesCopied += sz;
                        } else if (line.IndexOf(",SKIPPED,", StringComparison.OrdinalIgnoreCase) >= 0) {
                            TotalEvents++;
                            SkippedCount++;
                        } else {
                            TotalEvents++;
                        }
                    }
                }
            }
            Dirty = true;
            return loaded;
        }

        private static bool MatchesSearch(TransferEvent ev, string q) {
            if (ev.File != null && ev.File.ToLowerInvariant().IndexOf(q, StringComparison.Ordinal) >= 0) return true;
            if (ev.Reason != null && ev.Reason.ToLowerInvariant().IndexOf(q, StringComparison.Ordinal) >= 0) return true;
            if (ev.Status != null && ev.Status.ToLowerInvariant().IndexOf(q, StringComparison.Ordinal) >= 0) return true;
            return false;
        }

        private static string CsvEscape(string s) {
            if (string.IsNullOrEmpty(s)) return "";
            if (s.IndexOfAny(new char[] { ',', '"', '\r', '\n' }) >= 0) {
                return "\"" + s.Replace("\"", "\"\"") + "\"";
            }
            return s;
        }

        public static string[] ParseCsvLine(string line) {
            var res = new List<string>(7);
            var sb = new StringBuilder();
            bool inQuotes = false;
            for (int i = 0; i < line.Length; i++) {
                char c = line[i];
                if (inQuotes) {
                    if (c == '"') {
                        if (i + 1 < line.Length && line[i + 1] == '"') { sb.Append('"'); i++; }
                        else inQuotes = false;
                    } else sb.Append(c);
                } else {
                    if (c == '"') inQuotes = true;
                    else if (c == ',') { res.Add(sb.ToString()); sb.Length = 0; }
                    else sb.Append(c);
                }
            }
            res.Add(sb.ToString());
            return res.ToArray();
        }

        private static bool IsLocalDirectoryTarget(string localSrcRoot, string relPath) {
            if (string.IsNullOrEmpty(localSrcRoot) || string.IsNullOrEmpty(relPath)) return false;
            try {
                string full = Path.Combine(localSrcRoot, relPath.Replace('/', '\\'));
                return Directory.Exists(full);
            } catch {
                return false;
            }
        }

        private static bool IsSentinelTarget(string fRel) {
            if (string.IsNullOrEmpty(fRel)) return true;
            if (fRel.StartsWith("(") && fRel.EndsWith(")")) return true;
            if (fRel.StartsWith("GCS bucket", StringComparison.OrdinalIgnoreCase) ||
                fRel.StartsWith("Google drive root", StringComparison.OrdinalIgnoreCase) ||
                fRel.StartsWith("Local file system", StringComparison.OrdinalIgnoreCase)) return true;
            return false;
        }

        public static int ExportFailedPathsFromCsv(string csvPath, string outPath) {
            int ignored;
            return ExportFailedPathsFromCsv(csvPath, outPath, "", out ignored);
        }

        public static int ExportFailedPathsFromCsv(string csvPath, string outPath, string localSrcRoot, out int skippedDirs) {
            skippedDirs = 0;
            if (string.IsNullOrEmpty(csvPath) || string.IsNullOrEmpty(outPath) || !File.Exists(csvPath)) return 0;
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var seenDirs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var list = new List<string>();
            using (var fs = new FileStream(csvPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var sr = new StreamReader(fs, Encoding.UTF8, true, 65536)) {
                sr.ReadLine(); // skip header
                string line;
                while ((line = sr.ReadLine()) != null) {
                    if (line.Length == 0 || line.IndexOf(",FAILED,", StringComparison.OrdinalIgnoreCase) < 0) continue;
                    string[] cols = ParseCsvLine(line);
                    if (cols.Length < 3 || !string.Equals(cols[1], "FAILED", StringComparison.OrdinalIgnoreCase)) continue;
                    string fRel = (cols[2] ?? "").Trim();
                    string reason = cols.Length >= 7 ? (cols[6] ?? "") : "";
                    if (IsSentinelTarget(fRel)) continue;
                    fRel = fRel.Replace('\\', '/').TrimStart('/');
                    if (fRel.Length == 0) continue;
                    if (IsDirectoryFailureReason(reason) || IsLocalDirectoryTarget(localSrcRoot, fRel)) {
                        if (seenDirs.Add(fRel)) skippedDirs++;
                        continue;
                    }
                    if (seen.Add(fRel)) list.Add(fRel);
                }
            }
            if (list.Count == 0) return 0;
            using (var sw = new StreamWriter(outPath, false, new UTF8Encoding(false))) {
                for (int i = 0; i < list.Count; i++) sw.WriteLine(list[i]);
            }
            return list.Count;
        }

        public static int FilterFailedListFile(string inPath, string outPath, string localSrcRoot, out int skippedDirs) {
            skippedDirs = 0;
            if (string.IsNullOrEmpty(inPath) || string.IsNullOrEmpty(outPath) || !File.Exists(inPath)) return 0;
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var seenDirs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var list = new List<string>();
            using (var fs = new FileStream(inPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var sr = new StreamReader(fs, Encoding.UTF8)) {
                string line;
                while ((line = sr.ReadLine()) != null) {
                    string fRel = (line ?? "").Trim();
                    if (IsSentinelTarget(fRel)) continue;
                    fRel = fRel.Replace('\\', '/').TrimStart('/');
                    if (fRel.Length == 0) continue;
                    if (IsLocalDirectoryTarget(localSrcRoot, fRel)) {
                        if (seenDirs.Add(fRel)) skippedDirs++;
                        continue;
                    }
                    if (seen.Add(fRel)) list.Add(fRel);
                }
            }
            if (list.Count == 0) return 0;
            using (var sw = new StreamWriter(outPath, false, new UTF8Encoding(false))) {
                for (int i = 0; i < list.Count; i++) sw.WriteLine(list[i]);
            }
            return list.Count;
        }

        public static int ExportFailedTargets(string failedListPath, string csvPath, string outFilesPath, string outDirsPath, string localSrcRoot, out int dirCount) {
            dirCount = 0;
            var fileSet = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var dirSet = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var files = new List<string>();
            var dirs = new List<string>();

            if (!string.IsNullOrEmpty(failedListPath) && File.Exists(failedListPath)) {
                try {
                    using (var fs = new FileStream(failedListPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                    using (var sr = new StreamReader(fs, Encoding.UTF8)) {
                        string line;
                        while ((line = sr.ReadLine()) != null) {
                            string raw = (line ?? "").Trim();
                            bool explicitDir = false;
                            if (raw.StartsWith("DIR:", StringComparison.OrdinalIgnoreCase)) {
                                explicitDir = true;
                                raw = raw.Substring(4).Trim();
                            }
                            if (IsSentinelTarget(raw)) continue;
                            raw = raw.Replace('\\', '/').Trim('/');
                            if (raw.Length == 0) continue;
                            if (explicitDir || IsLocalDirectoryTarget(localSrcRoot, raw)) {
                                if (dirSet.Add(raw)) dirs.Add(raw);
                            } else {
                                if (fileSet.Add(raw)) files.Add(raw);
                            }
                        }
                    }
                } catch {}
            }

            if (!string.IsNullOrEmpty(csvPath) && File.Exists(csvPath)) {
                try {
                    using (var fs = new FileStream(csvPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                    using (var sr = new StreamReader(fs, Encoding.UTF8, true, 65536)) {
                        sr.ReadLine(); // skip header
                        string line;
                        while ((line = sr.ReadLine()) != null) {
                            if (line.Length == 0 || line.IndexOf(",FAILED,", StringComparison.OrdinalIgnoreCase) < 0) continue;
                            string[] cols = ParseCsvLine(line);
                            if (cols.Length < 3 || !string.Equals(cols[1], "FAILED", StringComparison.OrdinalIgnoreCase)) continue;
                            string fRel = (cols[2] ?? "").Trim();
                            string reason = cols.Length >= 7 ? (cols[6] ?? "") : "";
                            if (IsSentinelTarget(fRel)) continue;
                            fRel = fRel.Replace('\\', '/').Trim('/');
                            if (fRel.Length == 0) continue;
                            if (IsDirectoryFailureReason(reason) || IsLocalDirectoryTarget(localSrcRoot, fRel)) {
                                if (dirSet.Add(fRel)) dirs.Add(fRel);
                                fileSet.Remove(fRel);
                            } else if (!dirSet.Contains(fRel)) {
                                if (fileSet.Add(fRel)) files.Add(fRel);
                            }
                        }
                    }
                } catch {}
            }

            // Ensure no directory path accidentally remains in the files list
            if (dirSet.Count > 0 && files.Count > 0) {
                var cleanFiles = new List<string>(files.Count);
                for (int i = 0; i < files.Count; i++) {
                    if (!dirSet.Contains(files[i])) cleanFiles.Add(files[i]);
                }
                files = cleanFiles;
            }

            if (files.Count > 0 && !string.IsNullOrEmpty(outFilesPath)) {
                using (var sw = new StreamWriter(outFilesPath, false, new UTF8Encoding(false))) {
                    for (int i = 0; i < files.Count; i++) sw.WriteLine(files[i]);
                }
            }
            if (dirs.Count > 0 && !string.IsNullOrEmpty(outDirsPath)) {
                using (var sw = new StreamWriter(outDirsPath, false, new UTF8Encoding(false))) {
                    for (int i = 0; i < dirs.Count; i++) sw.WriteLine(dirs[i]);
                }
            }
            dirCount = dirs.Count;
            return files.Count;
        }

        public static string FormatBytes(long bytes) {
            if (bytes <= 0) return "0 B";
            string[] units = { "B", "KB", "MB", "GB", "TB" };
            double val = bytes;
            int u = 0;
            while (val >= 1024.0 && u < units.Length - 1) {
                val /= 1024.0;
                u++;
            }
            return u == 0 ? string.Format("{0} B", bytes) : string.Format("{0:0.##} {1}", val, units[u]);
        }

        public static string FastExtractJsonString(string json, string key) {
            if (string.IsNullOrEmpty(json) || string.IsNullOrEmpty(key)) return null;
            string token = "\"" + key + "\":";
            int idx = json.IndexOf(token, StringComparison.Ordinal);
            if (idx < 0) return null;
            int p = idx + token.Length;
            while (p < json.Length && (json[p] == ' ' || json[p] == '\t')) p++;
            if (p >= json.Length || json[p] != '"') return null;
            p++;
            var sb = new StringBuilder();
            while (p < json.Length) {
                char c = json[p++];
                if (c == '\\' && p < json.Length) {
                    char next = json[p++];
                    if (next == 'n') sb.Append(' ');
                    else if (next == 'r') { }
                    else if (next == 't') sb.Append(' ');
                    else sb.Append(next);
                } else if (c == '"') {
                    return sb.ToString();
                } else {
                    sb.Append(c);
                }
            }
            return sb.ToString();
        }

        public static long FastExtractJsonLong(string json, string key) {
            if (string.IsNullOrEmpty(json) || string.IsNullOrEmpty(key)) return -1;
            string token = "\"" + key + "\":";
            int idx = json.IndexOf(token, StringComparison.Ordinal);
            if (idx < 0) return -1;
            int p = idx + token.Length;
            while (p < json.Length && (json[p] == ' ' || json[p] == '\t')) p++;
            int start = p;
            if (p < json.Length && json[p] == '-') p++;
            while (p < json.Length && json[p] >= '0' && json[p] <= '9') p++;
            if (p <= start) return -1;
            long val;
            if (long.TryParse(json.Substring(start, p - start), out val)) return val;
            return -1;
        }

        public static double FastExtractJsonDouble(string json, string key) {
            if (string.IsNullOrEmpty(json) || string.IsNullOrEmpty(key)) return -1;
            string token = "\"" + key + "\":";
            int idx = json.IndexOf(token, StringComparison.Ordinal);
            if (idx < 0) return -1;
            int p = idx + token.Length;
            while (p < json.Length && (json[p] == ' ' || json[p] == '\t')) p++;
            int start = p;
            while (p < json.Length && ((json[p] >= '0' && json[p] <= '9') || json[p] == '.' || json[p] == '-' || json[p] == 'e' || json[p] == 'E' || json[p] == '+')) p++;
            if (p <= start) return -1;
            double val;
            if (double.TryParse(json.Substring(start, p - start), System.Globalization.NumberStyles.Float, System.Globalization.CultureInfo.InvariantCulture, out val)) return val;
            return -1;
        }

        public static void EnableDoubleBuffer(Control ctrl) {
            if (ctrl == null) return;
            try {
                PropertyInfo pi = ctrl.GetType().GetProperty("DoubleBuffered", BindingFlags.Instance | BindingFlags.NonPublic);
                if (pi != null) pi.SetValue(ctrl, true, null);
            } catch { }
        }
    }

    public static class ProcessTreeHelper {
        private const uint TH32CS_SNAPPROCESS = 0x00000002;
        private const int PROCESS_SUSPEND_RESUME = 0x0800;

        [StructLayout(LayoutKind.Sequential)]
        private struct PROCESSENTRY32 {
            public uint dwSize;
            public uint cntUsage;
            public uint th32ProcessID;
            public IntPtr th32DefaultHeapID;
            public uint th32ModuleID;
            public uint cntThreads;
            public uint th32ParentProcessID;
            public int pcPriClassBase;
            public uint dwFlags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string szExeFile;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr CreateToolhelp32Snapshot(uint dwFlags, uint th32ProcessID);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool Process32First(IntPtr hSnapshot, ref PROCESSENTRY32 lppe);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool Process32Next(IntPtr hSnapshot, ref PROCESSENTRY32 lppe);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr OpenProcess(int dwDesiredAccess, bool bInheritHandle, int dwProcessId);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        [DllImport("ntdll.dll")]
        private static extern int NtSuspendProcess(IntPtr processHandle);

        [DllImport("ntdll.dll")]
        private static extern int NtResumeProcess(IntPtr processHandle);

        private static List<int> GetProcessTreeIds(int rootPid) {
            var parentToChildren = new Dictionary<int, List<int>>();
            IntPtr snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
            if (snap != IntPtr.Zero && snap.ToInt64() != -1) {
                try {
                    PROCESSENTRY32 pe = new PROCESSENTRY32();
                    pe.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32));
                    if (Process32First(snap, ref pe)) {
                        do {
                            int pid = (int)pe.th32ProcessID;
                            int ppid = (int)pe.th32ParentProcessID;
                            List<int> children;
                            if (!parentToChildren.TryGetValue(ppid, out children)) {
                                children = new List<int>();
                                parentToChildren[ppid] = children;
                            }
                            children.Add(pid);
                        } while (Process32Next(snap, ref pe));
                    }
                } finally {
                    CloseHandle(snap);
                }
            }
            var result = new List<int>();
            var queue = new Queue<int>();
            queue.Enqueue(rootPid);
            var visited = new HashSet<int>();
            while (queue.Count > 0) {
                int curr = queue.Dequeue();
                if (!visited.Add(curr)) continue;
                result.Add(curr);
                List<int> children;
                if (parentToChildren.TryGetValue(curr, out children)) {
                    for (int i = 0; i < children.Count; i++) queue.Enqueue(children[i]);
                }
            }
            return result;
        }

        public static bool SetTreeSuspended(int rootPid, bool suspend) {
            var pids = GetProcessTreeIds(rootPid);
            bool anyOk = false;
            for (int i = 0; i < pids.Count; i++) {
                IntPtr h = OpenProcess(PROCESS_SUSPEND_RESUME, false, pids[i]);
                if (h != IntPtr.Zero) {
                    try {
                        int st = suspend ? NtSuspendProcess(h) : NtResumeProcess(h);
                        if (st == 0) anyOk = true;
                    } finally {
                        CloseHandle(h);
                    }
                }
            }
            return anyOk;
        }
    }
}
'@
    Add-Type -TypeDefinition $csharpCode -ReferencedAssemblies @("System.Windows.Forms", "System.Drawing")
}

# --- GLOBAL VARIABLES ---
$Global:JsonTempFile = [System.IO.Path]::GetFullPath("$env:TEMP\unified_out_$([guid]::NewGuid().ToString('N')).json")
$Global:RunLogFile = ""
$Global:ExcludeFile = ""
$Global:BatFile = ""
$Global:CurrentProcess = $null
$Global:StopTransfer = $false
$Global:IsPaused = $false
$Global:RetryFailedOnly = $false
$Global:FailedListFile = ""
$Global:ActiveCsvLogPath = ""
$Global:ActiveHtmlLogPath = ""
$Global:LoadingHistory = $false 
$Global:FullLogLines = New-Object System.Collections.ArrayList
$Global:EventStore = New-Object DataTransferTool.TransferEventStore(2500, 10000)
$Global:FilteredEvents = New-Object 'System.Collections.Generic.List[DataTransferTool.TransferEvent]'
$Global:ActiveJobs = @{}
$Global:TransferQueue = New-Object 'System.Collections.Generic.List[string]'
$Global:SelectedProfileId = $null
$Global:IsShuttingDown = $false
$Global:HeadlessProfileName = $RunProfile

# ENGINE FIX: UI Soft-Lock State Tracker
$Global:IsTransferring = $false
$Global:TotalTransferItems = 0

# Sorting States
$Global:SortCol = -1
$Global:SortAsc = $true

# App Data & Persistence
$Global:AppDir = Join-Path $env:APPDATA "DataTransferTool"
if (-not (Test-Path -LiteralPath $Global:AppDir)) { 
    try { New-Item -ItemType Directory -Path $Global:AppDir -ErrorAction Stop | Out-Null } catch {} 
}
$Global:DbPath = Join-Path $Global:AppDir "tasks_v1.json"
$Global:SettingsFile = Join-Path $Global:AppDir "settings.json"
$Global:TempConfig = Join-Path $Global:AppDir "rclone_persistent.conf" 
$Global:Tasks = @()
$Global:CurrentTaskId = $null

# Default System Exclusions initialized globally
$Global:DefaultFilters = @(
    "*\desktop.ini",
    "*\System Volume Information\",
    "*\Temporary Internet Files\",
    "*\thumbs.db",
    "\`$RECYCLE.BIN\",
    "\`$SysReset\",
    "\`$Windows.~BT\",
    "\`$Windows.~WS\",
    "\`$WinREAgent\",
    "\hiberfil.sys",
    "\pagefile.sys",
    "\swapfile.sys",
    "\Windows\csc\",
    "\Windows\debug\NtFrs*",
    "\Windows\ntfrs\jet\",
    "\Windows\Prefetch\",
    "\Windows\Registration\*.crmlog",
    "\Windows\sysvol\domain\DO_NOT_REMOVE_NtFrs_PreInstall_Directory\",
    "\Windows\sysvol\domain\NtFrs_PreExisting___See_EventLog\",
    "\Windows\sysvol\staging\domain\NTFRS_*",
    "\Windows\Temp\"
)

# UI FIX 1: Set Default Theme to Light Mode (IsDarkMode = $false)
$Global:AppSettings = [PSCustomObject]@{ RclonePath = ""; GCloudPath = ""; IsDarkMode = $false; IsDebugMode = $false; TransferThreads = 3; CustomFilters = @(); DriveClientId = ""; DriveClientSecret = ""; GcsAuthType = "UserOAuth"; GcsServiceAccountKeyPath = ""; ForceRcloneGcs = $false; AutoResumeOnQuotaOrNet = $false; AutoResumeMaxAttempts = 3; MinimizeToTray = $false; DisableHttp2 = $true; LogSkippedFiles = $false }

# Dual Engine States
$Global:SrcProvider = ""; $Global:DstProvider = ""
$Global:SrcPath = ""; $Global:DstPath = ""
$Global:SrcLocalPath = ""; $Global:DstLocalPath = ""
$Global:SrcIsFile = $false 
$Global:DriveMap = @{}
$Global:GcsTokenCache = @{}
$Global:GcsProjectCache = $null
$Global:GcsBucketCache = @{}
function Clear-GcsDiscoveryCaches {
    $Global:GcsTokenCache = @{}
    $Global:GcsProjectCache = $null
    $Global:GcsBucketCache = @{}
}

$Global:GCloudBin = ""
$Global:RcloneExe = ""
$Global:RemoteName = "GWorkspaceAuth"
$Global:GcsBridgeName = "GCSBridge"

$Global:ScriptDir = $PSScriptRoot
if ([string]::IsNullOrEmpty($Global:ScriptDir)) { 
    try {
        $Global:ScriptDir = [System.IO.Path]::GetDirectoryName([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName)
    } catch {}
}
if ([string]::IsNullOrEmpty($Global:ScriptDir)) { 
    $Global:ScriptDir = (Get-Location).Path
}

# --- 1. SYSTEM ENVIRONMENT & SETTINGS ---
try { Remove-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\App Paths\python.exe" -Name "(Default)" -ErrorAction Stop } catch {}
try { Remove-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\App Paths\python3.exe" -Name "(Default)" -ErrorAction Stop } catch {}

function Load-Settings {
    # Self-heal missing properties to prevent silent save failures
    if (-not (Get-Member -InputObject $Global:AppSettings -Name "ForceRcloneGcs" -ErrorAction SilentlyContinue)) {
        $Global:AppSettings | Add-Member -MemberType NoteProperty -Name "ForceRcloneGcs" -Value $false
    }
    if (-not (Get-Member -InputObject $Global:AppSettings -Name "AutoResumeOnQuotaOrNet" -ErrorAction SilentlyContinue)) {
        $Global:AppSettings | Add-Member -MemberType NoteProperty -Name "AutoResumeOnQuotaOrNet" -Value $false
    }
    if (-not (Get-Member -InputObject $Global:AppSettings -Name "AutoResumeMaxAttempts" -ErrorAction SilentlyContinue)) {
        $Global:AppSettings | Add-Member -MemberType NoteProperty -Name "AutoResumeMaxAttempts" -Value 3
    }
    if (-not (Get-Member -InputObject $Global:AppSettings -Name "MinimizeToTray" -ErrorAction SilentlyContinue)) {
        $Global:AppSettings | Add-Member -MemberType NoteProperty -Name "MinimizeToTray" -Value $false
    }
    if (-not (Get-Member -InputObject $Global:AppSettings -Name "DisableHttp2" -ErrorAction SilentlyContinue)) {
        $Global:AppSettings | Add-Member -MemberType NoteProperty -Name "DisableHttp2" -Value $true
    }
    if (-not (Get-Member -InputObject $Global:AppSettings -Name "LogSkippedFiles" -ErrorAction SilentlyContinue)) {
        $Global:AppSettings | Add-Member -MemberType NoteProperty -Name "LogSkippedFiles" -Value $false
    }
    
    try {
        if (Test-Path -LiteralPath $Global:SettingsFile -ErrorAction Stop) {
            $loaded = Get-Content -Raw -LiteralPath $Global:SettingsFile | ConvertFrom-Json 
            if ($loaded.RclonePath) { $Global:AppSettings.RclonePath = $loaded.RclonePath }
            if ($loaded.GCloudPath) { $Global:AppSettings.GCloudPath = $loaded.GCloudPath }
            if ($null -ne $loaded.IsDarkMode) { $Global:AppSettings.IsDarkMode = [bool]$loaded.IsDarkMode }
            if ($null -ne $loaded.IsDebugMode) { $Global:AppSettings.IsDebugMode = [bool]$loaded.IsDebugMode }
            if ($null -ne $loaded.TransferThreads) { $Global:AppSettings.TransferThreads = [int]$loaded.TransferThreads }
            if ($loaded.CustomFilters) { $Global:AppSettings.CustomFilters = $loaded.CustomFilters }
            if ($loaded.DriveClientId) { $Global:AppSettings.DriveClientId = $loaded.DriveClientId }
            if ($loaded.DriveClientSecret) { $Global:AppSettings.DriveClientSecret = $loaded.DriveClientSecret }
            if ($loaded.GcsAuthType) { $Global:AppSettings.GcsAuthType = $loaded.GcsAuthType }
            if ($loaded.GcsServiceAccountKeyPath) { $Global:AppSettings.GcsServiceAccountKeyPath = $loaded.GcsServiceAccountKeyPath }
            if ($null -ne $loaded.ForceRcloneGcs) { $Global:AppSettings.ForceRcloneGcs = [bool]$loaded.ForceRcloneGcs }
            if ($null -ne $loaded.AutoResumeOnQuotaOrNet) { $Global:AppSettings.AutoResumeOnQuotaOrNet = [bool]$loaded.AutoResumeOnQuotaOrNet }
            if ($null -ne $loaded.AutoResumeMaxAttempts) { $Global:AppSettings.AutoResumeMaxAttempts = [int]$loaded.AutoResumeMaxAttempts }
            if ($null -ne $loaded.MinimizeToTray) { $Global:AppSettings.MinimizeToTray = [bool]$loaded.MinimizeToTray }
            if ($null -ne $loaded.DisableHttp2) { $Global:AppSettings.DisableHttp2 = [bool]$loaded.DisableHttp2 }
            if ($null -ne $loaded.LogSkippedFiles) { $Global:AppSettings.LogSkippedFiles = [bool]$loaded.LogSkippedFiles }
        }
    } catch {}
}

function Save-Settings { $Global:AppSettings | ConvertTo-Json -Depth 2 | Out-File -LiteralPath $Global:SettingsFile -Encoding utf8 -Force }

Load-Settings
if ($null -eq $Global:AppSettings.CustomFilters -or $Global:AppSettings.CustomFilters.Count -eq 0) {
    $Global:AppSettings.CustomFilters = $Global:DefaultFilters
}
$Global:CustomFilters = $Global:AppSettings.CustomFilters

function Get-GcsServiceAccountInfo([string]$KeyPath) {
    if ([string]::IsNullOrWhiteSpace($KeyPath) -or -not (Test-Path -LiteralPath $KeyPath)) { return $null }
    try {
        $raw = Get-Content -LiteralPath $KeyPath -Raw -ErrorAction Stop
        $json = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($json.type -eq "service_account" -and $json.client_email) {
            return [PSCustomObject]@{
                client_email = $json.client_email
                project_id   = $json.project_id
                private_key_id = $json.private_key_id
            }
        }
    } catch {}
    return $null
}

function Activate-GcsServiceAccount([string]$KeyPath) {
    if ([string]::IsNullOrWhiteSpace($KeyPath) -or -not (Test-Path -LiteralPath $KeyPath)) { return $false }
    $info = Get-GcsServiceAccountInfo $KeyPath
    if (-not $info) { return $false }

    $gcmd = if ($Global:GCloudBin) { Join-Path $Global:GCloudBin "gcloud.cmd" } else { "gcloud.cmd" }
    try {
        $pInfo = New-Object System.Diagnostics.ProcessStartInfo
        $pInfo.FileName = "cmd.exe"
        $pInfo.Arguments = "/c `"`"$gcmd`" auth activate-service-account --key-file=`"$KeyPath`"`""
        $pInfo.UseShellExecute = $false
        $pInfo.CreateNoWindow = $true
        $pInfo.WorkingDirectory = $env:TEMP
        $p = [System.Diagnostics.Process]::Start($pInfo)
        $p.WaitForExit()
        if ($p.ExitCode -eq 0) {
            $Global:AppSettings.GcsAuthType = "ServiceAccount"
            $Global:AppSettings.GcsServiceAccountKeyPath = $KeyPath
            $env:GOOGLE_APPLICATION_CREDENTIALS = $KeyPath
            Save-Settings
            Set-RcloneEnvironment
            return $true
        }
    } catch {}
    return $false
}

function Revoke-GcsServiceAccount {
    $gcmd = if ($Global:GCloudBin) { Join-Path $Global:GCloudBin "gcloud.cmd" } else { "gcloud.cmd" }
    try {
        $info = Get-GcsServiceAccountInfo $Global:AppSettings.GcsServiceAccountKeyPath
        $acc = if ($info -and $info.client_email) { $info.client_email } else { "" }
        $arg = if ($acc) { "auth revoke `"$acc`" --quiet" } else { "auth revoke --all --quiet" }
        $pInfo = New-Object System.Diagnostics.ProcessStartInfo
        $pInfo.FileName = "cmd.exe"
        $pInfo.Arguments = "/c `"`"$gcmd`" $arg`""
        $pInfo.UseShellExecute = $false
        $pInfo.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($pInfo)
        $p.WaitForExit()
    } catch {}

    $Global:AppSettings.GcsServiceAccountKeyPath = ""
    try { Remove-Item Env:GOOGLE_APPLICATION_CREDENTIALS -ErrorAction SilentlyContinue } catch {}
    Save-Settings
    Set-RcloneEnvironment
    Set-GCloudEnvironment
}

function Set-RcloneEnvironment {
    $Global:RcloneExe = ""
    $customRcloneValid = $false
    try {
        if (![string]::IsNullOrWhiteSpace($Global:AppSettings.RclonePath) -and (Test-Path -LiteralPath $Global:AppSettings.RclonePath -ErrorAction Stop)) {
            $customRcloneValid = $true
        }
    } catch {}

    if ($customRcloneValid) {
        $Global:RcloneExe = $Global:AppSettings.RclonePath
    } else {
        $Global:RcloneExe = Join-Path -Path $Global:ScriptDir -ChildPath "rclone.exe"
        $localRcloneExists = $false
        try {
            if (Test-Path -LiteralPath $Global:RcloneExe -ErrorAction Stop) { $localRcloneExists = $true }
        } catch {}

        if (-not $localRcloneExists) { 
            try {
                $rCmd = Get-Command "rclone.exe" -ErrorAction Stop
                if ($rCmd) { $Global:RcloneExe = $rCmd.Source }
            } catch {
            }
        }
    }
    
    if ($Global:RcloneExe) {
        $saKeyOption = ""
        if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount" -and !([string]::IsNullOrWhiteSpace($Global:AppSettings.GcsServiceAccountKeyPath)) -and (Test-Path -LiteralPath $Global:AppSettings.GcsServiceAccountKeyPath -ErrorAction SilentlyContinue)) {
            $escapedKey = $Global:AppSettings.GcsServiceAccountKeyPath -replace '\\', '/'
            $saKeyOption = "`nservice_account_file = $escapedKey"
        }
        if ($Global:AppSettings.ForceRcloneGcs -and $Global:AppSettings.GcsAuthType -eq "UserOAuth") {
        # Let Rclone manage its own OAuth token
    } else {
        $confStr = "[$Global:GcsBridgeName]`ntype = google cloud storage`nenv_auth = true`nbucket_policy_only = true`ndirectory_markers = true$saKeyOption`n"
        try {
            if (-not (Test-Path -LiteralPath $Global:TempConfig -ErrorAction Stop)) { 
                $confStr | Out-File -LiteralPath $Global:TempConfig -Encoding utf8 -Force
            } else {
                $currentCfg = Get-Content -LiteralPath $Global:TempConfig -Raw
                $newCfg = [regex]::Replace($currentCfg, "(?ms)\[$([regex]::Escape($Global:GcsBridgeName))\].*?(?=(\[[^\]]+\]|\z))", "")
                $newCfg = $newCfg.Trim() + "`n`n" + $confStr.Trim() + "`n"
                $newCfg | Out-File -LiteralPath $Global:TempConfig -Encoding utf8 -Force
            }
        } catch {}
    }
    }
}

function Set-GCloudEnvironment {
    $Global:GCloudBin = ""
    $customGcloudValid = $false
    try {
        if (![string]::IsNullOrWhiteSpace($Global:AppSettings.GCloudPath) -and (Test-Path -LiteralPath $Global:AppSettings.GCloudPath -ErrorAction Stop)) {
            $customGcloudValid = $true
        }
    } catch {}

    if ($customGcloudValid) {
        $Global:GCloudBin = $Global:AppSettings.GCloudPath
        $env:Path += ";$Global:GCloudBin"
    } else {
        try {
            $gcloudCmd = Get-Command "gcloud.cmd" -ErrorAction Stop
            if ($gcloudCmd) { $Global:GCloudBin = Split-Path $gcloudCmd.Source }
        } catch {}

        if (!$Global:GCloudBin) {
            $defaultPaths = @("$env:LocalAppData\Google\Cloud SDK\google-cloud-sdk\bin", "${env:ProgramFiles(x86)}\Google\Cloud SDK\google-cloud-sdk\bin")
            foreach ($p in $defaultPaths) { 
                try {
                    if (Test-Path -LiteralPath "$p\gcloud.cmd" -ErrorAction Stop) { 
                        $env:Path += ";$p"
                        $Global:GCloudBin = $p
                        break 
                    }
                } catch {}
            }
        }
    }
    
    if ($Global:GCloudBin) {
        $sdkRoot = Split-Path $Global:GCloudBin
        $BundledPython = Join-Path $sdkRoot "platform\bundledpython\python.exe"
        try {
            if (Test-Path -LiteralPath $BundledPython -ErrorAction Stop) { $env:CLOUDSDK_PYTHON = $BundledPython }
        } catch {}
    }
    
    if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount" -and !([string]::IsNullOrWhiteSpace($Global:AppSettings.GcsServiceAccountKeyPath)) -and (Test-Path -LiteralPath $Global:AppSettings.GcsServiceAccountKeyPath -ErrorAction SilentlyContinue)) {
        $env:GOOGLE_APPLICATION_CREDENTIALS = $Global:AppSettings.GcsServiceAccountKeyPath
    } else {
        $adcPath = Join-Path $env:APPDATA "gcloud\application_default_credentials.json"
        try {
            if (Test-Path $adcPath -ErrorAction Stop) { $env:GOOGLE_APPLICATION_CREDENTIALS = $adcPath }
        } catch {}
    }
}

Set-RcloneEnvironment; Set-GCloudEnvironment

function Ensure-ProfileSchema($t) {
    if (-not $t) { return $false }
    $changed = $false
    $defaults = [ordered]@{
        Group = "Default"
        SyncMode = "Backup"
        ConflictPolicy = "newer"
        MaxDeletePercent = 25
        EnginePreference = "Auto"
        ProfileThreads = 0
        BisyncInitialized = $false
        ScheduleSummary = "Manual"
        StartDate = ""
        CompleteDate = ""
        LogData = ""
        LogFilePath = ""
        Exclusions = ""
        CustomFilters = ""
        LastResumedDate = ""
        CsvLogPath = ""
        HtmlLogPath = ""
        FailedListPath = ""
        FailedCount = 0
        TotalSourceItems = 0
        CumulativeCopied = 0
        CumulativeBytes = 0
        ResumeCount = 0
        IncludeGlobalFilters = $true
        LastEngineUsed = ""
        IncludedItems = @()
    }
    foreach ($k in $defaults.Keys) {
        if (-not $t.PSObject.Properties[$k]) {
            $t | Add-Member -MemberType NoteProperty -Name $k -Value $defaults[$k]
            $changed = $true
        }
    }
    if ([string]::IsNullOrWhiteSpace($t.Group)) { $t.Group = "Default"; $changed = $true }
    if ($t.SyncMode -notin @("Backup", "Mirror", "Move", "TwoWaySync")) { $t.SyncMode = "Backup"; $changed = $true }
    return $changed
}

function Load-Tasks {
    try {
        if (Test-Path -LiteralPath $Global:DbPath -ErrorAction Stop) {
            $Global:Tasks = (Get-Content -Raw -LiteralPath $Global:DbPath | ConvertFrom-Json)
        }
    } catch { 
        $Global:Tasks = @() 
    }
    if ($null -eq $Global:Tasks) { $Global:Tasks = @() }
    if ($Global:Tasks -isnot [array]) { $Global:Tasks = @($Global:Tasks) }

    # Auto-migrate legacy tasks_v1.json records & self-heal Active/Resuming after crash
    $healed = $false
    foreach ($t in $Global:Tasks) {
        if ($t) {
            if (Ensure-ProfileSchema $t) { $healed = $true }
            if ($t.Status -in @("Active", "Resuming", "Running", "Paused")) {
                $t.Status = "Aborted"
                $healed = $true
            }
        }
    }
    if ($healed) { Save-Tasks }
}
function Save-Tasks { $Global:Tasks | ConvertTo-Json -Depth 10 | Out-File -LiteralPath $Global:DbPath -Encoding utf8 -Force }

# --- 2. GUI INITIALIZATION (PROFILE MANAGER DESKTOP ARCHITECTURE v2.0.0) ---
$Form = New-Object System.Windows.Forms.Form
$Global:AppVersion = "2.1.15"
$Form.Text = "Data Transfer Tool v$($Global:AppVersion)"
$ScreenArea = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$AppWidth = 1280; $AppHeight = if ($ScreenArea.Height -lt 850) { [math]::Max(720, $ScreenArea.Height - 50) } else { 840 }
$Form.ClientSize = New-Object System.Drawing.Size($AppWidth, $AppHeight)
$Form.MinimumSize = New-Object System.Drawing.Size(1024, 680)
$Form.StartPosition = "CenterScreen"

try {
    $iconPath = if (-not [string]::IsNullOrEmpty($Global:ScriptDir)) { Join-Path -Path $Global:ScriptDir -ChildPath "network_transfer.ico" } else { "network_transfer.ico" }
    if ($iconPath -and (Test-Path -LiteralPath $iconPath -ErrorAction SilentlyContinue)) {
        $Form.Icon = New-Object System.Drawing.Icon($iconPath)
    } else {
        $procPath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        if ($procPath -and (Test-Path -LiteralPath $procPath -ErrorAction SilentlyContinue) -and $procPath.EndsWith(".exe", [System.StringComparison]::OrdinalIgnoreCase)) {
            $extractedIcon = [System.Drawing.Icon]::ExtractAssociatedIcon($procPath)
            if ($extractedIcon) { $Form.Icon = $extractedIcon }
        }
    }
} catch {}

$BgColor = [System.Drawing.Color]::FromArgb(255, 30, 30, 30); $PanelColor = [System.Drawing.Color]::FromArgb(255, 45, 45, 48)    
$InputColor = [System.Drawing.Color]::FromArgb(255, 37, 37, 38); $TextColor = [System.Drawing.Color]::White                         
$BorderColor = [System.Drawing.Color]::FromArgb(255, 85, 85, 85)   
$Form.BackColor = $BgColor; $Form.ForeColor = $TextColor

$BoldFont = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
$LogFont = New-Object System.Drawing.Font("Consolas", 8, [System.Drawing.FontStyle]::Regular)

function Set-FlatButton ($btn) {
    $btn.FlatStyle = "Flat"; $btn.FlatAppearance.BorderSize = 1; $btn.FlatAppearance.BorderColor = $BorderColor
    $btn.BackColor = $PanelColor; $btn.ForeColor = $TextColor
    $btn.Add_Paint({
        param($sender, $e)
        if (-not $sender.Enabled -and $Global:AppSettings.IsDarkMode) {
            $bgBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(37, 37, 38))
            $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(70, 70, 74))
            try {
                $e.Graphics.FillRectangle($bgBrush, $sender.ClientRectangle)
                $e.Graphics.DrawRectangle($pen, 0, 0, $sender.Width - 1, $sender.Height - 1)
                $flags = [System.Windows.Forms.TextFormatFlags]::HorizontalCenter -bor [System.Windows.Forms.TextFormatFlags]::VerticalCenter -bor [System.Windows.Forms.TextFormatFlags]::SingleLine
                [System.Windows.Forms.TextRenderer]::DrawText($e.Graphics, $sender.Text, $sender.Font, $sender.ClientRectangle, [System.Drawing.Color]::FromArgb(156, 163, 175), $flags)
            } finally {
                $bgBrush.Dispose(); $pen.Dispose()
            }
        }
    })
}

# --- TOP MENU STRIP ---
$MainMenu = New-Object System.Windows.Forms.MenuStrip
$MnuProfiles = New-Object System.Windows.Forms.ToolStripMenuItem("&Profiles")
$MiNewProfile = New-Object System.Windows.Forms.ToolStripMenuItem("&New Profile...")
$MiModifyProfile = New-Object System.Windows.Forms.ToolStripMenuItem("&Modify Profile...")
$MiDupProfile = New-Object System.Windows.Forms.ToolStripMenuItem("&Duplicate Profile")
$MiDelProfile = New-Object System.Windows.Forms.ToolStripMenuItem("De&lete Profile")
$MiClearAll = New-Object System.Windows.Forms.ToolStripMenuItem("Clear &All Profiles")
$MiExit = New-Object System.Windows.Forms.ToolStripMenuItem("E&xit")
foreach ($it in @($MiNewProfile, $MiModifyProfile, $MiDupProfile, $MiDelProfile, (New-Object System.Windows.Forms.ToolStripSeparator), $MiClearAll, (New-Object System.Windows.Forms.ToolStripSeparator), $MiExit)) { [void]$MnuProfiles.DropDownItems.Add($it) }

$MnuTasks = New-Object System.Windows.Forms.ToolStripMenuItem("&Tasks")
$MiRun = New-Object System.Windows.Forms.ToolStripMenuItem("&Run Selected")
$MiSimRun = New-Object System.Windows.Forms.ToolStripMenuItem("&Simulated Run (Differences Preview)")
$MiQueueAdd = New-Object System.Windows.Forms.ToolStripMenuItem("Add to &Queue")
$MiPause = New-Object System.Windows.Forms.ToolStripMenuItem("&Pause / Resume")
$MiStop = New-Object System.Windows.Forms.ToolStripMenuItem("S&top Selected")
$MiRetryFailed = New-Object System.Windows.Forms.ToolStripMenuItem("Retry &Failed Files Only")
foreach ($it in @($MiRun, $MiSimRun, $MiQueueAdd, (New-Object System.Windows.Forms.ToolStripSeparator), $MiPause, $MiStop, $MiRetryFailed)) { [void]$MnuTasks.DropDownItems.Add($it) }

$MnuView = New-Object System.Windows.Forms.ToolStripMenuItem("&View")
$MiOpenHtml = New-Object System.Windows.Forms.ToolStripMenuItem("Open &HTML Audit Report")
$MiOpenCsv = New-Object System.Windows.Forms.ToolStripMenuItem("Open &CSV Event Log")
$MiOpenTxt = New-Object System.Windows.Forms.ToolStripMenuItem("Open Raw &TXT Log")
$MiToggleTheme = New-Object System.Windows.Forms.ToolStripMenuItem("Toggle &Dark / Light Theme")
foreach ($it in @($MiOpenHtml, $MiOpenCsv, $MiOpenTxt, (New-Object System.Windows.Forms.ToolStripSeparator), $MiToggleTheme)) { [void]$MnuView.DropDownItems.Add($it) }

$MnuSettings = New-Object System.Windows.Forms.ToolStripMenuItem("&Settings")
$MiGlobalSettings = New-Object System.Windows.Forms.ToolStripMenuItem("&Global Settings...")
$MiGlobalFilters = New-Object System.Windows.Forms.ToolStripMenuItem("Global &Exclusion Filters...")
$MiMinTray = New-Object System.Windows.Forms.ToolStripMenuItem("Minimize to System &Tray Now")
foreach ($it in @($MiGlobalSettings, $MiGlobalFilters, $MiMinTray)) { [void]$MnuSettings.DropDownItems.Add($it) }

$MnuHelp = New-Object System.Windows.Forms.ToolStripMenuItem("&Help")
$MiUserGuide = New-Object System.Windows.Forms.ToolStripMenuItem("Open &User Guide")
[void]$MnuHelp.DropDownItems.Add($MiUserGuide)

foreach ($it in @($MnuProfiles, $MnuTasks, $MnuView, $MnuSettings, $MnuHelp)) { [void]$MainMenu.Items.Add($it) }
$Form.MainMenuStrip = $MainMenu

# --- ACTION TOOLBAR ---
$MainToolbar = New-Object System.Windows.Forms.ToolStrip
$MainToolbar.GripStyle = "Hidden"
$MainToolbar.RenderMode = "System"
$TbNew = New-Object System.Windows.Forms.ToolStripButton("New")
$TbModify = New-Object System.Windows.Forms.ToolStripButton("Modify")
$TbRun = New-Object System.Windows.Forms.ToolStripButton("Run")
$TbSimRun = New-Object System.Windows.Forms.ToolStripButton("Simulated Run")
$TbQueueAdd = New-Object System.Windows.Forms.ToolStripButton("+ Queue")
$TbPause = New-Object System.Windows.Forms.ToolStripButton("Pause")
$TbStop = New-Object System.Windows.Forms.ToolStripButton("Stop")
$TbRetryFailed = New-Object System.Windows.Forms.ToolStripButton("Retry Failed")
$TbHtmlLog = New-Object System.Windows.Forms.ToolStripButton("HTML Report")
$TbCsvLog = New-Object System.Windows.Forms.ToolStripButton("CSV Log")
$TbDelete = New-Object System.Windows.Forms.ToolStripButton("Delete")
$TbSettings = New-Object System.Windows.Forms.ToolStripButton("Settings")
$TbTheme = New-Object System.Windows.Forms.ToolStripButton("Theme")
foreach ($it in @(
    $TbNew, $TbModify, (New-Object System.Windows.Forms.ToolStripSeparator),
    $TbRun, $TbSimRun, $TbQueueAdd, (New-Object System.Windows.Forms.ToolStripSeparator),
    $TbPause, $TbStop, $TbRetryFailed, (New-Object System.Windows.Forms.ToolStripSeparator),
    $TbHtmlLog, $TbCsvLog, (New-Object System.Windows.Forms.ToolStripSeparator),
    $TbDelete, $TbSettings, $TbTheme
)) { [void]$MainToolbar.Items.Add($it) }

# --- BOTTOM STATUS STRIP ---
$StatusBar = New-Object System.Windows.Forms.StatusStrip
$LblStatusSummary = New-Object System.Windows.Forms.ToolStripStatusLabel("Active: 0 | Paused: 0 | Queued: 0 | Profiles: 0")
$LblStatusSummary.Spring = $true
$LblStatusSummary.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
$LblStatusRight = New-Object System.Windows.Forms.ToolStripStatusLabel("Ready")
foreach ($it in @($LblStatusSummary, $LblStatusRight)) { [void]$StatusBar.Items.Add($it) }

# --- SYSTEM TRAY ICON ---
$TrayIcon = New-Object System.Windows.Forms.NotifyIcon
$TrayIcon.Text = "Data Transfer Tool v$($Global:AppVersion)"
$TrayIcon.Icon = if ($Form.Icon) { $Form.Icon } else { [System.Drawing.SystemIcons]::Application }
$TrayIcon.Visible = $true
$TrayMenu = New-Object System.Windows.Forms.ContextMenuStrip
$TrayShow = $TrayMenu.Items.Add("Show Data Transfer Tool")
$TrayPause = $TrayMenu.Items.Add("Pause / Resume Active Job")
[void]$TrayMenu.Items.Add("-")
$TrayExit = $TrayMenu.Items.Add("Exit")
$TrayIcon.ContextMenuStrip = $TrayMenu

# --- MAIN VERTICAL SPLIT: TOP=PROFILES & QUEUE, BOTTOM=LIVE DETAILS & RAW CONSOLE ---
$SplitMainVertical = New-Object System.Windows.Forms.SplitContainer
$SplitMainVertical.Orientation = [System.Windows.Forms.Orientation]::Horizontal
$SplitMainVertical.Dock = "Fill"; $SplitMainVertical.BorderStyle = "FixedSingle"; $SplitMainVertical.SplitterWidth = 6

$Form.Controls.Add($SplitMainVertical)
$Form.Controls.Add($MainToolbar)
$Form.Controls.Add($MainMenu)
$Form.Controls.Add($StatusBar)
$MainMenu.SendToBack()
$StatusBar.BringToFront()
$SplitMainVertical.BringToFront()

# --- TOP PANE: FILTER/QUEUE BAR + PROFILES GRID ---
$PTopProfiles = $SplitMainVertical.Panel1
$PQueueBar = New-Object System.Windows.Forms.Panel; $PQueueBar.Dock = "Top"; $PQueueBar.Height = 36; $PTopProfiles.Controls.Add($PQueueBar)

$LblGroupFilter = New-Object System.Windows.Forms.Label; $LblGroupFilter.Text = "Group:"; $LblGroupFilter.Font = $BoldFont; $LblGroupFilter.AutoSize = $true; $LblGroupFilter.Location = New-Object System.Drawing.Point(8, 10); $PQueueBar.Controls.Add($LblGroupFilter)
$CmbGroupFilter = New-Object System.Windows.Forms.ComboBox; $CmbGroupFilter.Location = New-Object System.Drawing.Point(56, 7); $CmbGroupFilter.Size = New-Object System.Drawing.Size(130, 22); $CmbGroupFilter.DropDownStyle = "DropDownList"; $CmbGroupFilter.FlatStyle = "Flat"; [void]$CmbGroupFilter.Items.Add("All Groups"); $CmbGroupFilter.SelectedIndex = 0; $PQueueBar.Controls.Add($CmbGroupFilter)

$LblProfileSearch = New-Object System.Windows.Forms.Label; $LblProfileSearch.Text = "Search:"; $LblProfileSearch.Font = $BoldFont; $LblProfileSearch.AutoSize = $true; $LblProfileSearch.Location = New-Object System.Drawing.Point(198, 10); $PQueueBar.Controls.Add($LblProfileSearch)
$TxtProfileSearch = New-Object System.Windows.Forms.TextBox; $TxtProfileSearch.Location = New-Object System.Drawing.Point(252, 7); $TxtProfileSearch.Size = New-Object System.Drawing.Size(180, 22); $TxtProfileSearch.BorderStyle = "FixedSingle"; $PQueueBar.Controls.Add($TxtProfileSearch)

$BtnQueueAdd = New-Object System.Windows.Forms.Button; $BtnQueueAdd.Text = "+ Queue"; $BtnQueueAdd.Location = New-Object System.Drawing.Point(445, 6); $BtnQueueAdd.Size = New-Object System.Drawing.Size(72, 24); Set-FlatButton $BtnQueueAdd; $PQueueBar.Controls.Add($BtnQueueAdd)
$BtnQueueUp = New-Object System.Windows.Forms.Button; $BtnQueueUp.Text = "Up"; $BtnQueueUp.Location = New-Object System.Drawing.Point(522, 6); $BtnQueueUp.Size = New-Object System.Drawing.Size(44, 24); Set-FlatButton $BtnQueueUp; $PQueueBar.Controls.Add($BtnQueueUp)
$BtnQueueDown = New-Object System.Windows.Forms.Button; $BtnQueueDown.Text = "Down"; $BtnQueueDown.Location = New-Object System.Drawing.Point(570, 6); $BtnQueueDown.Size = New-Object System.Drawing.Size(52, 24); Set-FlatButton $BtnQueueDown; $PQueueBar.Controls.Add($BtnQueueDown)
$BtnQueueNext = New-Object System.Windows.Forms.Button; $BtnQueueNext.Text = "Run Next"; $BtnQueueNext.Location = New-Object System.Drawing.Point(626, 6); $BtnQueueNext.Size = New-Object System.Drawing.Size(74, 24); Set-FlatButton $BtnQueueNext; $PQueueBar.Controls.Add($BtnQueueNext)
$BtnQueueRemove = New-Object System.Windows.Forms.Button; $BtnQueueRemove.Text = "Dequeue"; $BtnQueueRemove.Location = New-Object System.Drawing.Point(704, 6); $BtnQueueRemove.Size = New-Object System.Drawing.Size(72, 24); Set-FlatButton $BtnQueueRemove; $PQueueBar.Controls.Add($BtnQueueRemove)

$BtnRunNow = New-Object System.Windows.Forms.Button; $BtnRunNow.Text = "RUN"; $BtnRunNow.Font = $BoldFont; $BtnRunNow.Location = New-Object System.Drawing.Point(860, 5); $BtnRunNow.Size = New-Object System.Drawing.Size(80, 26); $BtnRunNow.Anchor = "Top, Right"; $BtnRunNow.FlatStyle = "Flat"; $BtnRunNow.FlatAppearance.BorderSize = 0; $BtnRunNow.BackColor = "MediumSeaGreen"; $BtnRunNow.ForeColor = "Black"; $PQueueBar.Controls.Add($BtnRunNow)
$BtnSimRun = New-Object System.Windows.Forms.Button; $BtnSimRun.Text = "PREVIEW"; $BtnSimRun.Font = $BoldFont; $BtnSimRun.Location = New-Object System.Drawing.Point(946, 5); $BtnSimRun.Size = New-Object System.Drawing.Size(88, 26); $BtnSimRun.Anchor = "Top, Right"; Set-FlatButton $BtnSimRun; $PQueueBar.Controls.Add($BtnSimRun)
$BtnPause = New-Object System.Windows.Forms.Button; $BtnPause.Text = "PAUSE"; $BtnPause.Font = $BoldFont; $BtnPause.Enabled = $false; $BtnPause.Location = New-Object System.Drawing.Point(1040, 5); $BtnPause.Size = New-Object System.Drawing.Size(88, 26); $BtnPause.Anchor = "Top, Right"; $BtnPause.FlatStyle = "Flat"; $BtnPause.FlatAppearance.BorderSize = 0; $BtnPause.BackColor = "Goldenrod"; $BtnPause.ForeColor = "Black"; $PQueueBar.Controls.Add($BtnPause)
$BtnStop = New-Object System.Windows.Forms.Button; $BtnStop.Text = "STOP"; $BtnStop.Font = $BoldFont; $BtnStop.Enabled = $false; $BtnStop.Location = New-Object System.Drawing.Point(1134, 5); $BtnStop.Size = New-Object System.Drawing.Size(80, 26); $BtnStop.Anchor = "Top, Right"; $BtnStop.FlatStyle = "Flat"; $BtnStop.FlatAppearance.BorderSize = 0; $BtnStop.BackColor = "IndianRed"; $BtnStop.ForeColor = "White"; $PQueueBar.Controls.Add($BtnStop)

$DgvProfiles = New-Object System.Windows.Forms.DataGridView
$DgvProfiles.Dock = "Fill"
$DgvProfiles.ReadOnly = $true
$DgvProfiles.AllowUserToAddRows = $false
$DgvProfiles.AllowUserToDeleteRows = $false
$DgvProfiles.AllowUserToResizeRows = $false
$DgvProfiles.RowHeadersVisible = $false
$DgvProfiles.SelectionMode = "FullRowSelect"
$DgvProfiles.MultiSelect = $false
$DgvProfiles.BorderStyle = "FixedSingle"
$DgvProfiles.AutoSizeRowsMode = "None"
$DgvProfiles.RowTemplate.Height = 24
$DgvProfiles.Font = New-Object System.Drawing.Font("Segoe UI", 9)
[DataTransferTool.TransferEventStore]::EnableDoubleBuffer($DgvProfiles)

$pColName = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $pColName.HeaderText = "Profile Name"; $pColName.Width = 175
$pColGroup = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $pColGroup.HeaderText = "Group"; $pColGroup.Width = 90
$pColMode = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $pColMode.HeaderText = "Sync Mode"; $pColMode.Width = 95
$pColStatus = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $pColStatus.HeaderText = "Status / Queue"; $pColStatus.Width = 125
$DgvProfiles.ShowCellToolTips = $true; $pColProg = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $pColProg.HeaderText = "Progress / Speed"; $pColProg.Width = 185
$pColLast = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $pColLast.HeaderText = "Last Run"; $pColLast.Width = 115
$pColSched = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $pColSched.HeaderText = "Schedule"; $pColSched.Width = 105
$pColRoute = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $pColRoute.HeaderText = "Source -> Destination"; $pColRoute.AutoSizeMode = "Fill"
foreach ($c in @($pColName, $pColGroup, $pColMode, $pColStatus, $pColProg, $pColLast, $pColSched, $pColRoute)) { [void]$DgvProfiles.Columns.Add($c) }
$PTopProfiles.Controls.Add($DgvProfiles)
$DgvProfiles.BringToFront()

# Right-click context menu on Profiles Grid
$CtxProfiles = New-Object System.Windows.Forms.ContextMenuStrip
$CtxRun = $CtxProfiles.Items.Add("Run Selected Profile")
$CtxSimRun = $CtxProfiles.Items.Add("Simulated Run (Differences Preview)")
$CtxRetryFailed = $CtxProfiles.Items.Add("Retry Failed Files Only")
[void]$CtxProfiles.Items.Add("-")
$CtxPause = $CtxProfiles.Items.Add("Pause / Resume")
$CtxStop = $CtxProfiles.Items.Add("Stop Transfer")
[void]$CtxProfiles.Items.Add("-")
$CtxQueueAdd = $CtxProfiles.Items.Add("Add to Queue")
$CtxQueueUp = $CtxProfiles.Items.Add("Move Up in Queue")
$CtxQueueDown = $CtxProfiles.Items.Add("Move Down in Queue")
$CtxQueueNext = $CtxProfiles.Items.Add("Run Next in Queue")
$CtxQueueRemove = $CtxProfiles.Items.Add("Remove from Queue")
[void]$CtxProfiles.Items.Add("-")
$CtxModify = $CtxProfiles.Items.Add("Modify Profile...")
$CtxAssignGroup = New-Object System.Windows.Forms.ToolStripMenuItem("Assign to Group")
[void]$CtxProfiles.Items.Add($CtxAssignGroup)
$CtxDuplicate = $CtxProfiles.Items.Add("Duplicate Profile")
$CtxDelete = $CtxProfiles.Items.Add("Delete Profile")
[void]$CtxProfiles.Items.Add("-")
$CtxHtml = $CtxProfiles.Items.Add("Open HTML Audit Report")
$CtxCsv = $CtxProfiles.Items.Add("Open CSV Event Log")
$CtxTxt = $CtxProfiles.Items.Add("Open Raw TXT Log")
$DgvProfiles.ContextMenuStrip = $CtxProfiles

# Compatibility button references for dialogs & theme reuse
$BtnSettings = New-Object System.Windows.Forms.Button; Set-FlatButton $BtnSettings
$BtnUpload = $BtnRunNow

# --- BOTTOM PANEL (Live Details Grid + Raw Console + Progress) ---
$PBotOuter = $SplitMainVertical.Panel2

$PLogTop = New-Object System.Windows.Forms.Panel; $PLogTop.Dock = "Top"; $PLogTop.Height = 32; $PBotOuter.Controls.Add($PLogTop)

$PnlLogRight = New-Object System.Windows.Forms.FlowLayoutPanel; $PnlLogRight.Dock = "Right"; $PnlLogRight.AutoSize = $true; $PnlLogRight.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink; $PnlLogRight.FlowDirection = "LeftToRight"; $PnlLogRight.WrapContents = $false; $PnlLogRight.Padding = New-Object System.Windows.Forms.Padding(8, 5, 8, 0); $PnlLogRight.BackColor = [System.Drawing.Color]::Transparent
$LblProgress = New-Object System.Windows.Forms.Label; $LblProgress.Text = "Overall Progress (0%):"; $LblProgress.Font = $BoldFont; $LblProgress.AutoSize = $true; $LblProgress.Margin = New-Object System.Windows.Forms.Padding(0, 3, 8, 0); $PnlLogRight.Controls.Add($LblProgress)
$PrgTotal = New-Object System.Windows.Forms.ProgressBar; $PrgTotal.Size = New-Object System.Drawing.Size(155, 20); $PrgTotal.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 0); $PrgTotal.Style = "Continuous"; $PnlLogRight.Controls.Add($PrgTotal)

$PnlLogLeft = New-Object System.Windows.Forms.FlowLayoutPanel; $PnlLogLeft.Dock = "Fill"; $PnlLogLeft.FlowDirection = "LeftToRight"; $PnlLogLeft.WrapContents = $false; $PnlLogLeft.Padding = New-Object System.Windows.Forms.Padding(6, 4, 6, 0); $PnlLogLeft.BackColor = [System.Drawing.Color]::Transparent
$LblFolderCount = New-Object System.Windows.Forms.Label; $LblFolderCount.Text = "Item(s): 0 out of 0"; $LblFolderCount.Font = $BoldFont; $LblFolderCount.AutoSize = $true; $LblFolderCount.Margin = New-Object System.Windows.Forms.Padding(2, 4, 12, 0); $PnlLogLeft.Controls.Add($LblFolderCount)

$BtnOpenLog = New-Object System.Windows.Forms.Button
$BtnOpenLog.Text = "Open HTML Report"
$BtnOpenLog.Size = New-Object System.Drawing.Size(122, 23)
$BtnOpenLog.Margin = New-Object System.Windows.Forms.Padding(0, 0, 6, 0)
Set-FlatButton $BtnOpenLog
$PnlLogLeft.Controls.Add($BtnOpenLog)

$BtnOpenCsv = New-Object System.Windows.Forms.Button
$BtnOpenCsv.Text = "Open CSV"
$BtnOpenCsv.Size = New-Object System.Drawing.Size(76, 23)
$BtnOpenCsv.Margin = New-Object System.Windows.Forms.Padding(0, 0, 6, 0)
Set-FlatButton $BtnOpenCsv
$PnlLogLeft.Controls.Add($BtnOpenCsv)

$BtnOpenTxt = New-Object System.Windows.Forms.Button
$BtnOpenTxt.Text = "Open TXT"
$BtnOpenTxt.Size = New-Object System.Drawing.Size(76, 23)
$BtnOpenTxt.Margin = New-Object System.Windows.Forms.Padding(0, 0, 6, 0)
Set-FlatButton $BtnOpenTxt
$PnlLogLeft.Controls.Add($BtnOpenTxt)

$PLogTop.Controls.Add($PnlLogLeft)
$PLogTop.Controls.Add($PnlLogRight)

$TabLogs = New-Object System.Windows.Forms.TabControl; $TabLogs.Dock = "Fill"
$TabLive = New-Object System.Windows.Forms.TabPage; $TabLive.Text = "Live Details"
$TabRaw = New-Object System.Windows.Forms.TabPage; $TabRaw.Text = "Raw Console"

$PFilterBar = New-Object System.Windows.Forms.Panel; $PFilterBar.Dock = "Top"; $PFilterBar.Height = 28
$ChkShowCopied = New-Object System.Windows.Forms.CheckBox; $ChkShowCopied.Text = "Copied"; $ChkShowCopied.Checked = $true; $ChkShowCopied.AutoSize = $true; $ChkShowCopied.Location = New-Object System.Drawing.Point(6, 5); $PFilterBar.Controls.Add($ChkShowCopied)
$ChkShowSkipped = New-Object System.Windows.Forms.CheckBox; $ChkShowSkipped.Text = "Skipped"; $ChkShowSkipped.Checked = $true; $ChkShowSkipped.AutoSize = $true; $ChkShowSkipped.Location = New-Object System.Drawing.Point(78, 5); $PFilterBar.Controls.Add($ChkShowSkipped)
$ChkShowFailed = New-Object System.Windows.Forms.CheckBox; $ChkShowFailed.Text = "Failed / Warn"; $ChkShowFailed.Checked = $true; $ChkShowFailed.AutoSize = $true; $ChkShowFailed.Location = New-Object System.Drawing.Point(154, 5); $PFilterBar.Controls.Add($ChkShowFailed)
$LblLogSearch = New-Object System.Windows.Forms.Label; $LblLogSearch.Text = "Filter:"; $LblLogSearch.AutoSize = $true; $LblLogSearch.Location = New-Object System.Drawing.Point(258, 7); $PFilterBar.Controls.Add($LblLogSearch)
$TxtLogSearch = New-Object System.Windows.Forms.TextBox; $TxtLogSearch.Location = New-Object System.Drawing.Point(296, 4); $TxtLogSearch.Size = New-Object System.Drawing.Size(180, 20); $TxtLogSearch.BorderStyle = "FixedSingle"; $PFilterBar.Controls.Add($TxtLogSearch)
$LblEventStats = New-Object System.Windows.Forms.Label; $LblEventStats.Text = "Showing: 0 | Copied: 0 | Skipped/Unchanged: 0 | Failed: 0"; $LblEventStats.AutoSize = $false; $LblEventStats.AutoEllipsis = $true; $LblEventStats.Location = New-Object System.Drawing.Point(488, 7); $LblEventStats.Size = New-Object System.Drawing.Size(760, 18); $LblEventStats.Anchor = "Top, Left, Right"; $PFilterBar.Controls.Add($LblEventStats)

$PnlActiveTransfer = New-Object System.Windows.Forms.Panel; $PnlActiveTransfer.Dock = "Top"; $PnlActiveTransfer.Height = 26; $PnlActiveTransfer.Visible = $false
$LblActiveTransfer = New-Object System.Windows.Forms.Label; $LblActiveTransfer.Dock = "Fill"; $LblActiveTransfer.Font = New-Object System.Drawing.Font("Consolas", 8.5, [System.Drawing.FontStyle]::Bold); $LblActiveTransfer.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft; $LblActiveTransfer.AutoEllipsis = $true; $LblActiveTransfer.Padding = New-Object System.Windows.Forms.Padding(6, 0, 6, 0); $LblActiveTransfer.Text = ""
$PnlActiveTransfer.Controls.Add($LblActiveTransfer)

$DgvDetails = New-Object System.Windows.Forms.DataGridView
$DgvDetails.Dock = "Fill"
$DgvDetails.VirtualMode = $true
$DgvDetails.ShowCellToolTips = $true
$DgvDetails.ReadOnly = $true
$DgvDetails.AllowUserToAddRows = $false
$DgvDetails.AllowUserToDeleteRows = $false
$DgvDetails.AllowUserToResizeRows = $false
$DgvDetails.RowHeadersVisible = $false
$DgvDetails.SelectionMode = "FullRowSelect"
$DgvDetails.MultiSelect = $false
$DgvDetails.BorderStyle = "FixedSingle"
$DgvDetails.AutoSizeRowsMode = "None"
$DgvDetails.RowTemplate.Height = 20
$DgvDetails.Font = New-Object System.Drawing.Font("Consolas", 8.5)
[DataTransferTool.TransferEventStore]::EnableDoubleBuffer($DgvDetails)

$colTime = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $colTime.HeaderText = "Time"; $colTime.Width = 72
$colStatus = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $colStatus.HeaderText = "Status"; $colStatus.Width = 98
$colFile = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $colFile.HeaderText = "File / Object"; $colFile.Width = 360
$colSize = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $colSize.HeaderText = "Size"; $colSize.Width = 76
$colSpeed = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $colSpeed.HeaderText = "Speed"; $colSpeed.Width = 86
$colReason = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $colReason.HeaderText = "Details / Reason"; $colReason.AutoSizeMode = "Fill"
foreach ($c in @($colTime, $colStatus, $colFile, $colSize, $colSpeed, $colReason)) { [void]$DgvDetails.Columns.Add($c) }

$DgvDetails.Add_CellValueNeeded({
    param($sender, $e)
    if ($e.RowIndex -lt 0 -or $e.RowIndex -ge $Global:FilteredEvents.Count) { return }
    $ev = $Global:FilteredEvents[$e.RowIndex]
    switch ($e.ColumnIndex) {
        0 { $e.Value = $ev.Time }
        1 { $e.Value = $ev.Status }
        2 { $e.Value = $ev.File }
        3 { $e.Value = $ev.SizeHuman }
        4 { $e.Value = $ev.Speed }
        5 { $e.Value = $ev.Reason }
    }
})

$DgvDetails.Add_CellFormatting({
    param($sender, $e)
    if ($e.ColumnIndex -ne 1 -or $e.RowIndex -lt 0 -or $e.RowIndex -ge $Global:FilteredEvents.Count) { return }
    $st = $Global:FilteredEvents[$e.RowIndex].Status
    if ($st -eq "COPIED") { $e.CellStyle.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightGreen } else { [System.Drawing.Color]::DarkGreen } }
    elseif ($st -eq "TRANSFERRING" -or $st -eq "SCANNING") { $e.CellStyle.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::Cyan } else { [System.Drawing.Color]::RoyalBlue } }
    elseif ($st -eq "SKIPPED") { $e.CellStyle.ForeColor = [System.Drawing.Color]::Gray }
    elseif ($st -eq "FAILED") { $e.CellStyle.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightCoral } else { [System.Drawing.Color]::Crimson } }
    elseif ($st -eq "WARNING") { $e.CellStyle.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::Gold } else { [System.Drawing.Color]::DarkOrange } }
})

$TabLive.Controls.Add($DgvDetails)
$TabLive.Controls.Add($PnlActiveTransfer)
$TabLive.Controls.Add($PFilterBar)

$RtbLog = New-Object System.Windows.Forms.RichTextBox; $RtbLog.Dock = "Fill"; $RtbLog.BackColor = "Black"; $RtbLog.ForeColor = "LightGray"; $RtbLog.Font = $LogFont; $RtbLog.ReadOnly = $true; $RtbLog.BorderStyle = "FixedSingle"
$TabRaw.Controls.Add($RtbLog)

[void]$TabLogs.TabPages.Add($TabLive)
[void]$TabLogs.TabPages.Add($TabRaw)
$PBotOuter.Controls.Add($TabLogs)
$PLogTop.BringToFront(); $TabLogs.BringToFront()

# --- REUSABLE TABBED PROFILE EDITOR DIALOG (5 REAL CATEGORIES, ZERO PLACEHOLDERS) ---
$ProfileEditorForm = New-Object System.Windows.Forms.Form
$ProfileEditorForm.Text = "Profile Configuration"
$ProfileEditorForm.Size = New-Object System.Drawing.Size(1080, 720)
$ProfileEditorForm.MinimumSize = New-Object System.Drawing.Size(960, 620)
$ProfileEditorForm.StartPosition = "CenterParent"
if ($Form.Icon) { $ProfileEditorForm.Icon = $Form.Icon }

$PnlEditorBottom = New-Object System.Windows.Forms.Panel; $PnlEditorBottom.Dock = "Bottom"; $PnlEditorBottom.Height = 44; $ProfileEditorForm.Controls.Add($PnlEditorBottom)
$BtnProfSave = New-Object System.Windows.Forms.Button; $BtnProfSave.Text = "Save Profile"; $BtnProfSave.Font = $BoldFont; $BtnProfSave.Size = New-Object System.Drawing.Size(120, 30); $BtnProfSave.Location = New-Object System.Drawing.Point(670, 7); $BtnProfSave.Anchor = "Top, Right"; $BtnProfSave.FlatStyle = "Flat"; $BtnProfSave.FlatAppearance.BorderSize = 0; $BtnProfSave.BackColor = "MediumSeaGreen"; $BtnProfSave.ForeColor = "Black"; $PnlEditorBottom.Controls.Add($BtnProfSave)
$BtnProfSaveQueue = New-Object System.Windows.Forms.Button; $BtnProfSaveQueue.Text = "Save && Add to Queue"; $BtnProfSaveQueue.Font = $BoldFont; $BtnProfSaveQueue.Size = New-Object System.Drawing.Size(155, 30); $BtnProfSaveQueue.Location = New-Object System.Drawing.Point(796, 7); $BtnProfSaveQueue.Anchor = "Top, Right"; Set-FlatButton $BtnProfSaveQueue; $PnlEditorBottom.Controls.Add($BtnProfSaveQueue)
$BtnProfCancel = New-Object System.Windows.Forms.Button; $BtnProfCancel.Text = "Cancel"; $BtnProfCancel.Size = New-Object System.Drawing.Size(90, 30); $BtnProfCancel.Location = New-Object System.Drawing.Point(958, 7); $BtnProfCancel.Anchor = "Top, Right"; Set-FlatButton $BtnProfCancel; $PnlEditorBottom.Controls.Add($BtnProfCancel)

$SplitEditor = New-Object System.Windows.Forms.SplitContainer
$SplitEditor.Dock = "Fill"; $SplitEditor.BorderStyle = "FixedSingle"; $SplitEditor.SplitterWidth = 5; $SplitEditor.FixedPanel = "Panel1"
$ProfileEditorForm.Controls.Add($SplitEditor)
$SplitEditor.BringToFront()
$SplitEditor.SplitterDistance = 185

$TvProfileNav = New-Object System.Windows.Forms.TreeView
$TvProfileNav.Dock = "Fill"; $TvProfileNav.HideSelection = $false; $TvProfileNav.FullRowSelect = $true; $TvProfileNav.ShowLines = $false; $TvProfileNav.ItemHeight = 28; $TvProfileNav.Font = $BoldFont
[void]$TvProfileNav.Nodes.Add("General", "1. General")
[void]$TvProfileNav.Nodes.Add("Endpoints", "2. Source & Destination")
[void]$TvProfileNav.Nodes.Add("SyncRules", "3. Sync & Safety Rules")
[void]$TvProfileNav.Nodes.Add("Filters", "4. Exclusion Filters")
[void]$TvProfileNav.Nodes.Add("Schedule", "5. Schedule")
$SplitEditor.Panel1.Controls.Add($TvProfileNav)

$PnlEditorCards = $SplitEditor.Panel2

# Card 1: General
$CardGeneral = New-Object System.Windows.Forms.Panel; $CardGeneral.Dock = "Fill"; $CardGeneral.Padding = New-Object System.Windows.Forms.Padding(16); $PnlEditorCards.Controls.Add($CardGeneral)
$lblGenHdr = New-Object System.Windows.Forms.Label; $lblGenHdr.Text = "General Profile Configuration"; $lblGenHdr.Font = New-Object System.Drawing.Font("Segoe UI", 12, [System.Drawing.FontStyle]::Bold); $lblGenHdr.Location = New-Object System.Drawing.Point(16, 14); $lblGenHdr.AutoSize = $true; $CardGeneral.Controls.Add($lblGenHdr)

$lblPN = New-Object System.Windows.Forms.Label; $lblPN.Text = "Profile Name:"; $lblPN.Font = $BoldFont; $lblPN.Location = New-Object System.Drawing.Point(16, 62); $lblPN.AutoSize = $true; $CardGeneral.Controls.Add($lblPN)
$TxtProfName = New-Object System.Windows.Forms.TextBox; $TxtProfName.Location = New-Object System.Drawing.Point(175, 59); $TxtProfName.Size = New-Object System.Drawing.Size(360, 24); $TxtProfName.BorderStyle = "FixedSingle"; $CardGeneral.Controls.Add($TxtProfName)

$lblPG = New-Object System.Windows.Forms.Label; $lblPG.Text = "Profile Group:"; $lblPG.Font = $BoldFont; $lblPG.Location = New-Object System.Drawing.Point(16, 102); $lblPG.AutoSize = $true; $CardGeneral.Controls.Add($lblPG)
$CmbProfGroup = New-Object System.Windows.Forms.ComboBox; $CmbProfGroup.Location = New-Object System.Drawing.Point(175, 99); $CmbProfGroup.Size = New-Object System.Drawing.Size(260, 24); $CmbProfGroup.DropDownStyle = "DropDown"; $CmbProfGroup.FlatStyle = "Flat"; [void]$CmbProfGroup.Items.Add("Default"); $CmbProfGroup.Text = "Default"; $CardGeneral.Controls.Add($CmbProfGroup)

$lblPM = New-Object System.Windows.Forms.Label; $lblPM.Text = "Transfer / Sync Mode:"; $lblPM.Font = $BoldFont; $lblPM.Location = New-Object System.Drawing.Point(16, 142); $lblPM.AutoSize = $true; $CardGeneral.Controls.Add($lblPM)
$CmbProfSyncMode = New-Object System.Windows.Forms.ComboBox; $CmbProfSyncMode.Location = New-Object System.Drawing.Point(175, 139); $CmbProfSyncMode.Size = New-Object System.Drawing.Size(260, 24); $CmbProfSyncMode.DropDownStyle = "DropDownList"; $CmbProfSyncMode.FlatStyle = "Flat"; [void]$CmbProfSyncMode.Items.AddRange(@("Backup (Additive Copy)", "Mirror (Exact Clone)", "Move (Delete Source)", "2-Way Sync (Bidirectional)")); $CmbProfSyncMode.SelectedIndex = 0; $CardGeneral.Controls.Add($CmbProfSyncMode)

$lblPE = New-Object System.Windows.Forms.Label; $lblPE.Text = "Transfer Engine:"; $lblPE.Font = $BoldFont; $lblPE.Location = New-Object System.Drawing.Point(16, 182); $lblPE.AutoSize = $true; $CardGeneral.Controls.Add($lblPE)
$CmbProfEngine = New-Object System.Windows.Forms.ComboBox; $CmbProfEngine.Location = New-Object System.Drawing.Point(175, 179); $CmbProfEngine.Size = New-Object System.Drawing.Size(260, 24); $CmbProfEngine.DropDownStyle = "DropDownList"; $CmbProfEngine.FlatStyle = "Flat"; [void]$CmbProfEngine.Items.AddRange(@("Auto (Recommended)", "Force Rclone Engine")); $CmbProfEngine.SelectedIndex = 0; $CardGeneral.Controls.Add($CmbProfEngine)

$lblPT = New-Object System.Windows.Forms.Label; $lblPT.Text = "Worker Threads:"; $lblPT.Font = $BoldFont; $lblPT.Location = New-Object System.Drawing.Point(16, 222); $lblPT.AutoSize = $true; $CardGeneral.Controls.Add($lblPT)
$CmbProfThreads = New-Object System.Windows.Forms.ComboBox; $CmbProfThreads.Location = New-Object System.Drawing.Point(175, 219); $CmbProfThreads.Size = New-Object System.Drawing.Size(260, 24); $CmbProfThreads.DropDownStyle = "DropDownList"; $CmbProfThreads.FlatStyle = "Flat"; [void]$CmbProfThreads.Items.AddRange(@("Use Global Default", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15", "16")); $CmbProfThreads.SelectedIndex = 0; $CardGeneral.Controls.Add($CmbProfThreads)

$LblGenSummary = New-Object System.Windows.Forms.Label; $LblGenSummary.Text = "Select '2. Source & Destination' on the left to configure storage endpoints, authentication, and granular folder/file inclusions."; $LblGenSummary.Location = New-Object System.Drawing.Point(16, 275); $LblGenSummary.Size = New-Object System.Drawing.Size(640, 48); $CardGeneral.Controls.Add($LblGenSummary)

# Card 2: Source & Destination (Hosts existing dual-pane Build-BrowserPanel)
$CardEndpoints = New-Object System.Windows.Forms.Panel; $CardEndpoints.Dock = "Fill"; $CardEndpoints.Visible = $false; $PnlEditorCards.Controls.Add($CardEndpoints)
$SplitBrowsers = New-Object System.Windows.Forms.SplitContainer
$SplitBrowsers.Orientation = [System.Windows.Forms.Orientation]::Vertical
$SplitBrowsers.Dock = "Fill"; $SplitBrowsers.BorderStyle = "FixedSingle"; $SplitBrowsers.SplitterWidth = 6
$CardEndpoints.Controls.Add($SplitBrowsers)

# Helper for generic Provider UI creation 
function Build-BrowserPanel($Panel, $TitleStr, $Prefix) {
    if ($Prefix -eq "Src") {
        $Global:SplitSrc = New-Object System.Windows.Forms.SplitContainer
        $Global:SplitSrc.Orientation = [System.Windows.Forms.Orientation]::Horizontal
        $Global:SplitSrc.Dock = "Fill"; $Global:SplitSrc.BorderStyle = "FixedSingle"; $Global:SplitSrc.SplitterWidth = 6
        $Global:SplitSrc.FixedPanel = [System.Windows.Forms.FixedPanel]::Panel1
        $Panel.Controls.Add($Global:SplitSrc)
        $Global:SplitSrc.BringToFront()
        $TargetPanelTop = $Global:SplitSrc.Panel1
        $TargetPanelBot = $Global:SplitSrc.Panel2
    } else {
        $TargetPanelTop = $Panel
        $TargetPanelBot = $Panel
    }

    $PTop = New-Object System.Windows.Forms.Panel; $PTop.Dock = "Top"; $PTop.Height = 145; $TargetPanelTop.Controls.Add($PTop)
    $yOff = 38 
    if ($Prefix -eq "Src") {
        $LblTName = New-Object System.Windows.Forms.Label; $LblTName.Text = "Profile Name:"; $LblTName.Font = $BoldFont; $LblTName.Location = New-Object System.Drawing.Point(5, 10); $LblTName.AutoSize = $true; $PTop.Controls.Add($LblTName)
        $TxtTName = New-Object System.Windows.Forms.TextBox; $TxtTName.Location = New-Object System.Drawing.Point(125, 7); $TxtTName.Size = New-Object System.Drawing.Size(250, 25); $TxtTName.Anchor = "Top, Left"; $TxtTName.BackColor = $InputColor; $TxtTName.ForeColor = $TextColor; $TxtTName.BorderStyle = "FixedSingle"; $PTop.Controls.Add($TxtTName)
        Set-Variable -Name "TxtTaskName" -Value $TxtTName -Scope Global
    }

    $LblTitle = New-Object System.Windows.Forms.Label; $LblTitle.Text = $TitleStr; $LblTitle.Font = $BoldFont; $LblTitle.Location = New-Object System.Drawing.Point(5, $yOff); $LblTitle.AutoSize = $true; $PTop.Controls.Add($LblTitle)
    $CmbProv = New-Object System.Windows.Forms.ComboBox; $CmbProv.Location = New-Object System.Drawing.Point(125, ($yOff - 3)); $CmbProv.Size = New-Object System.Drawing.Size(250, 25); $CmbProv.DropDownStyle = "DropDownList"; $CmbProv.BackColor = $InputColor; $CmbProv.ForeColor = $TextColor; $CmbProv.FlatStyle = "Flat"; [void]$CmbProv.Items.AddRange(@("--- Select Storage ---", "Google Cloud Storage", "Google Drive", "Local Storage")); $CmbProv.SelectedIndex = 0; $CmbProv.Anchor = "Top, Left"; $PTop.Controls.Add($CmbProv)
    
    $CmbAuth = New-Object System.Windows.Forms.ComboBox; $CmbAuth.Location = New-Object System.Drawing.Point(5, ($yOff + 26)); $CmbAuth.Size = New-Object System.Drawing.Size(172, 25); $CmbAuth.DropDownStyle = "DropDownList"; $CmbAuth.BackColor = $InputColor; $CmbAuth.ForeColor = $TextColor; $CmbAuth.FlatStyle = "Flat"; [void]$CmbAuth.Items.AddRange(@("GCS OAuth (gcloud SDK)", "GCS OAuth (Rclone)", "Service Account (.json)")); $CmbAuth.SelectedIndex = 0; $CmbAuth.Visible = $false; $CmbAuth.Anchor = "Top, Left"; $PTop.Controls.Add($CmbAuth)
    $BtnAu = New-Object System.Windows.Forms.Button; $BtnAu.Text = "Login/Auth"; $BtnAu.Location = New-Object System.Drawing.Point(5, ($yOff + 26)); $BtnAu.Size = New-Object System.Drawing.Size(95, 25); $BtnAu.Enabled = $false; Set-FlatButton $BtnAu; $PTop.Controls.Add($BtnAu)
    $BtnOut = New-Object System.Windows.Forms.Button; $BtnOut.Text = "Sign Out"; $BtnOut.Location = New-Object System.Drawing.Point(105, ($yOff + 26)); $BtnOut.Size = New-Object System.Drawing.Size(85, 25); $BtnOut.Enabled = $false; $BtnOut.Visible = $false; Set-FlatButton $BtnOut; $PTop.Controls.Add($BtnOut)
    $LblStat = New-Object System.Windows.Forms.Label; $LblStat.Text = "Not Connected"; $LblStat.ForeColor = "LightCoral"; $LblStat.Location = New-Object System.Drawing.Point(195, ($yOff + 30)); $LblStat.AutoSize = $true; $PTop.Controls.Add($LblStat)
    
    $CmbProj = New-Object System.Windows.Forms.ComboBox; $CmbProj.Location = New-Object System.Drawing.Point(5, ($yOff + 55)); $CmbProj.Size = New-Object System.Drawing.Size(160, 25); $CmbProj.DropDownStyle = "DropDown"; $CmbProj.FlatStyle = "Flat"; $CmbProj.Visible = $false; $CmbProj.Anchor = "Top, Left"; $PTop.Controls.Add($CmbProj)
    $CmbBuc = New-Object System.Windows.Forms.ComboBox; $CmbBuc.Location = New-Object System.Drawing.Point(175, ($yOff + 55)); $CmbBuc.Size = New-Object System.Drawing.Size(200, 25); $CmbBuc.DropDownStyle = "DropDownList"; $CmbBuc.FlatStyle = "Flat"; $CmbBuc.Visible = $false; $CmbBuc.Anchor = "Top, Left"; $PTop.Controls.Add($CmbBuc)
    $BtnLoc = New-Object System.Windows.Forms.Button; $BtnLoc.Text = "Select Folder"; $BtnLoc.Location = New-Object System.Drawing.Point(5, ($yOff + 55)); $BtnLoc.Size = New-Object System.Drawing.Size(100, 25); Set-FlatButton $BtnLoc; $BtnLoc.Visible = $false; $PTop.Controls.Add($BtnLoc)
    
    if ($Prefix -eq "Src") {
        $BtnFilter = New-Object System.Windows.Forms.Button; $BtnFilter.Text = "Filters"; $BtnFilter.Location = New-Object System.Drawing.Point(110, ($yOff + 55)); $BtnFilter.Size = New-Object System.Drawing.Size(90, 25); Set-FlatButton $BtnFilter; $BtnFilter.Visible = $false; $PTop.Controls.Add($BtnFilter)
        Set-Variable -Name "BtnSrcFilter" -Value $BtnFilter -Scope Global
    }

    $LblPth = New-Object System.Windows.Forms.Label; $LblPth.Text = "Path: /"; $LblPth.Location = New-Object System.Drawing.Point(5, ($yOff + 85)); $LblPth.Size = New-Object System.Drawing.Size(390, 20); $LblPth.Anchor = "Top, Left, Right"; $LblPth.AutoSize = $false; $LblPth.AutoEllipsis = $true; $PTop.Controls.Add($LblPth)

    if ($Prefix -eq "Src") {
        $PBot = New-Object System.Windows.Forms.Panel; $PBot.Dock = "Fill"; $TargetPanelBot.Controls.Add($PBot)
        $PBotTop = New-Object System.Windows.Forms.Panel; $PBotTop.Dock = "Top"; $PBotTop.Height = 35; $PBot.Controls.Add($PBotTop)
        $LblExc = New-Object System.Windows.Forms.Label; $LblExc.Text = "Include:"; $LblExc.Font = $BoldFont; $LblExc.Location = New-Object System.Drawing.Point(5, 8); $LblExc.AutoSize = $true; $PBotTop.Controls.Add($LblExc)
        $BtnCAll = New-Object System.Windows.Forms.Button; $BtnCAll.Text = "Check All"; $BtnCAll.Location = New-Object System.Drawing.Point(65, 5); $BtnCAll.Size = New-Object System.Drawing.Size(75, 25); Set-FlatButton $BtnCAll; $PBotTop.Controls.Add($BtnCAll)
        $BtnUAll = New-Object System.Windows.Forms.Button; $BtnUAll.Text = "Uncheck All"; $BtnUAll.Location = New-Object System.Drawing.Point(145, 5); $BtnUAll.Size = New-Object System.Drawing.Size(85, 25); Set-FlatButton $BtnUAll; $PBotTop.Controls.Add($BtnUAll)
        $LblSrcSort = New-Object System.Windows.Forms.Label; $LblSrcSort.Text = "Sort:"; $LblSrcSort.Font = $BoldFont; $LblSrcSort.Location = New-Object System.Drawing.Point(240, 8); $LblSrcSort.AutoSize = $true; $PBotTop.Controls.Add($LblSrcSort)
        $CmbSrcSrt = New-Object System.Windows.Forms.ComboBox; $CmbSrcSrt.Location = New-Object System.Drawing.Point(280, 5); $CmbSrcSrt.Size = New-Object System.Drawing.Size(85, 25); $CmbSrcSrt.DropDownStyle = "DropDownList"; $CmbSrcSrt.FlatStyle = "Flat"; [void]$CmbSrcSrt.Items.AddRange(@("Name (A-Z)", "Name (Z-A)", "Date (New)", "Date (Old)")); $CmbSrcSrt.SelectedIndex = 0; $PBotTop.Controls.Add($CmbSrcSrt)
        Set-Variable -Name "BtnCheckAll" -Value $BtnCAll -Scope Global
        Set-Variable -Name "BtnUncheckAll" -Value $BtnUAll -Scope Global
        Set-Variable -Name "CmbSrcSort" -Value $CmbSrcSrt -Scope Global
        $ChkList = New-Object System.Windows.Forms.CheckedListBox; $ChkList.Dock = "Fill"; $ChkList.IntegralHeight = $false; $ChkList.CheckOnClick = $true; $ChkList.BackColor = $InputColor; $ChkList.ForeColor = $TextColor; $ChkList.BorderStyle = "FixedSingle"; $PBot.Controls.Add($ChkList)
        $ChkList.BringToFront()
        Set-Variable -Name "ChkExclusions" -Value $ChkList -Scope Global
    } else {
        $PBot = New-Object System.Windows.Forms.Panel; $PBot.Dock = "Bottom"; $PBot.Height = 35; $TargetPanelBot.Controls.Add($PBot)
        $LblSort = New-Object System.Windows.Forms.Label; $LblSort.Text = "Sort:"; $LblSort.Font = $BoldFont; $LblSort.Location = New-Object System.Drawing.Point(5, 8); $LblSort.AutoSize = $true; $PBot.Controls.Add($LblSort)
        $CmbSrt = New-Object System.Windows.Forms.ComboBox; $CmbSrt.Location = New-Object System.Drawing.Point(45, 5); $CmbSrt.Size = New-Object System.Drawing.Size(100, 25); $CmbSrt.DropDownStyle = "DropDownList"; $CmbSrt.FlatStyle = "Flat"; [void]$CmbSrt.Items.AddRange(@("Name (A-Z)", "Name (Z-A)", "Date (New)", "Date (Old)")); $CmbSrt.SelectedIndex = 0; $PBot.Controls.Add($CmbSrt)
        Set-Variable -Name "CmbSort" -Value $CmbSrt -Scope Global
        $BtnRef = New-Object System.Windows.Forms.Button; $BtnRef.Text = "Refresh"; $BtnRef.Location = New-Object System.Drawing.Point(150, 5); $BtnRef.Size = New-Object System.Drawing.Size(70, 25); $BtnRef.Enabled = $false; Set-FlatButton $BtnRef; $PBot.Controls.Add($BtnRef)
        $BtnNFolder = New-Object System.Windows.Forms.Button; $BtnNFolder.Text = "New Folder"; $BtnNFolder.Location = New-Object System.Drawing.Point(225, 5); $BtnNFolder.Size = New-Object System.Drawing.Size(80, 25); $BtnNFolder.Enabled = $false; Set-FlatButton $BtnNFolder; $PBot.Controls.Add($BtnNFolder)
        Set-Variable -Name "BtnDstRef" -Value $BtnRef -Scope Global
        Set-Variable -Name "BtnDstNewF" -Value $BtnNFolder -Scope Global
    }

    $Lbx = New-Object System.Windows.Forms.ListBox; $Lbx.Dock = "Fill"; $Lbx.IntegralHeight = $false; $Lbx.Font = $LogFont; $Lbx.Enabled = $false; $Lbx.BackColor = $InputColor; $Lbx.ForeColor = $TextColor; $Lbx.BorderStyle = "FixedSingle"; $Lbx.DisplayMember = "DisplayString"; $TargetPanelTop.Controls.Add($Lbx)
    $Lbx.BringToFront()
    
    $CmbProj.Add_KeyDown({
        param($sender, $e)
        if ($e.KeyCode -eq 'Enter') {
            $e.SuppressKeyPress = $true
            $IsSource = ($sender -eq $Global:CmbSrcProjList)
            $Prov = if ($IsSource) { $Global:SrcProvider } else { $Global:DstProvider }
            if ($Prov -eq "GCS") { Handle-ProjChange $IsSource }
        }
    })
    $CmbBuc.Add_Enter({ if ($this.Text -match "Type Bucket") { $this.Text = "" } })
    $CmbBuc.Add_KeyDown({
        param($sender, $e)
        if ($e.KeyCode -eq 'Enter') {
            $e.SuppressKeyPress = $true
            $IsSource = ($sender -eq $Global:CmbSrcBucList)
            $locLbx  = if ($IsSource) { $Global:LbxSrcDir } else { $Global:LbxDstDir }
            $val = $sender.Text.Trim()
            if (![string]::IsNullOrWhiteSpace($val) -and $val -notmatch "Type Bucket" -and $val -notmatch "--- Bucket ---" -and $val -notmatch "Select Bucket" -and $val -notmatch "Loading buckets") {
                $locLbx.Enabled = $true
                if ($IsSource) { $Global:SrcPath = "" } else { $Global:DstPath = ""; $Global:BtnDstNewF.Enabled = $true; $Global:BtnDstRef.Enabled = $true }
                Update-Directory $IsSource
            }
        }
    })
    Set-Variable -Name "Cmb${Prefix}Provider" -Value $CmbProv -Scope Global; Set-Variable -Name "Cmb${Prefix}AuthType" -Value $CmbAuth -Scope Global; Set-Variable -Name "Btn${Prefix}Auth" -Value $BtnAu -Scope Global; Set-Variable -Name "Btn${Prefix}SignOut" -Value $BtnOut -Scope Global; Set-Variable -Name "Lbl${Prefix}AuthStatus" -Value $LblStat -Scope Global; Set-Variable -Name "Cmb${Prefix}ProjList" -Value $CmbProj -Scope Global; Set-Variable -Name "Cmb${Prefix}BucList" -Value $CmbBuc -Scope Global; Set-Variable -Name "Btn${Prefix}Loc" -Value $BtnLoc -Scope Global; Set-Variable -Name "Lbl${Prefix}Path" -Value $LblPth -Scope Global; Set-Variable -Name "Lbx${Prefix}Dir" -Value $Lbx -Scope Global
}

Build-BrowserPanel $SplitBrowsers.Panel1 "Source Storage:" "Src"
Build-BrowserPanel $SplitBrowsers.Panel2 "Target Storage:" "Dst"

$TxtProfName.Add_TextChanged({ if ($Global:TxtTaskName -and $Global:TxtTaskName.Text -ne $TxtProfName.Text) { $Global:TxtTaskName.Text = $TxtProfName.Text } })
$Global:TxtTaskName.Add_TextChanged({ if ($TxtProfName -and $TxtProfName.Text -ne $Global:TxtTaskName.Text) { $TxtProfName.Text = $Global:TxtTaskName.Text } })

# Card 3: Sync & Safety Rules
$CardSyncRules = New-Object System.Windows.Forms.Panel; $CardSyncRules.Dock = "Fill"; $CardSyncRules.Visible = $false; $CardSyncRules.Padding = New-Object System.Windows.Forms.Padding(16); $PnlEditorCards.Controls.Add($CardSyncRules)
$lblSyncHdr = New-Object System.Windows.Forms.Label; $lblSyncHdr.Text = "Sync Behavior & Safety Guardrails"; $lblSyncHdr.Font = New-Object System.Drawing.Font("Segoe UI", 12, [System.Drawing.FontStyle]::Bold); $lblSyncHdr.Location = New-Object System.Drawing.Point(16, 14); $lblSyncHdr.AutoSize = $true; $CardSyncRules.Controls.Add($lblSyncHdr)

$LblSyncModeInfo = New-Object System.Windows.Forms.Label; $LblSyncModeInfo.Text = "Backup (Additive Copy): Copies new and modified files from Source to Destination. Never deletes destination files."; $LblSyncModeInfo.Location = New-Object System.Drawing.Point(16, 56); $LblSyncModeInfo.Size = New-Object System.Drawing.Size(700, 44); $CardSyncRules.Controls.Add($LblSyncModeInfo)
$LblMirrorWarn = New-Object System.Windows.Forms.Label; $LblMirrorWarn.Text = "WARNING: Destructive mode active. Review changes with 'Simulated Run' before running."; $LblMirrorWarn.Font = $BoldFont; $LblMirrorWarn.ForeColor = [System.Drawing.Color]::IndianRed; $LblMirrorWarn.Location = New-Object System.Drawing.Point(16, 106); $LblMirrorWarn.Size = New-Object System.Drawing.Size(700, 24); $LblMirrorWarn.Visible = $false; $CardSyncRules.Controls.Add($LblMirrorWarn)

$lblMaxDel = New-Object System.Windows.Forms.Label; $lblMaxDel.Text = "Safety Cap - Max Delete % (Mirror / 2-Way Sync):"; $lblMaxDel.Font = $BoldFont; $lblMaxDel.Location = New-Object System.Drawing.Point(16, 148); $lblMaxDel.AutoSize = $true; $CardSyncRules.Controls.Add($lblMaxDel)
$NumMaxDelete = New-Object System.Windows.Forms.NumericUpDown; $NumMaxDelete.Location = New-Object System.Drawing.Point(340, 145); $NumMaxDelete.Size = New-Object System.Drawing.Size(70, 22); $NumMaxDelete.Minimum = 1; $NumMaxDelete.Maximum = 100; $NumMaxDelete.Value = 25; $CardSyncRules.Controls.Add($NumMaxDelete)

$lblConflict = New-Object System.Windows.Forms.Label; $lblConflict.Text = "2-Way Sync Conflict Resolution Policy:"; $lblConflict.Font = $BoldFont; $lblConflict.Location = New-Object System.Drawing.Point(16, 190); $lblConflict.AutoSize = $true; $CardSyncRules.Controls.Add($lblConflict)
$CmbConflictPolicy = New-Object System.Windows.Forms.ComboBox; $CmbConflictPolicy.Location = New-Object System.Drawing.Point(340, 187); $CmbConflictPolicy.Size = New-Object System.Drawing.Size(220, 24); $CmbConflictPolicy.DropDownStyle = "DropDownList"; $CmbConflictPolicy.FlatStyle = "Flat"; [void]$CmbConflictPolicy.Items.AddRange(@("newer (Keep Newer Modified)", "larger (Keep Larger File)", "path1 (Source Wins)", "path2 (Destination Wins)")); $CmbConflictPolicy.SelectedIndex = 0; $CardSyncRules.Controls.Add($CmbConflictPolicy)

$ChkForceResync = New-Object System.Windows.Forms.CheckBox; $ChkForceResync.Text = "Initialize / Force Baseline (--resync) on next 2-Way Sync run"; $ChkForceResync.Location = New-Object System.Drawing.Point(16, 232); $ChkForceResync.Size = New-Object System.Drawing.Size(480, 24); $ChkForceResync.Checked = $false; $CardSyncRules.Controls.Add($ChkForceResync)

# Card 4: Per-Profile Exclusion Filters (Dock-safe layout so buttons are always visible)
$CardFilters = New-Object System.Windows.Forms.Panel; $CardFilters.Dock = "Fill"; $CardFilters.Visible = $false; $CardFilters.Padding = New-Object System.Windows.Forms.Padding(16); $PnlEditorCards.Controls.Add($CardFilters)

$PnlFiltTop = New-Object System.Windows.Forms.Panel; $PnlFiltTop.Dock = "Top"; $PnlFiltTop.Height = 62
$lblFiltHdr = New-Object System.Windows.Forms.Label; $lblFiltHdr.Text = "Per-Profile Exclusion Filters (Glob Patterns)"; $lblFiltHdr.Font = New-Object System.Drawing.Font("Segoe UI", 12, [System.Drawing.FontStyle]::Bold); $lblFiltHdr.Location = New-Object System.Drawing.Point(0, 0); $lblFiltHdr.AutoSize = $true; $PnlFiltTop.Controls.Add($lblFiltHdr)
$ChkProfIncGlobal = New-Object System.Windows.Forms.CheckBox; $ChkProfIncGlobal.Text = "Also apply Global Exclusion Filters (shared across all profiles)"; $ChkProfIncGlobal.Checked = $true; $ChkProfIncGlobal.Location = New-Object System.Drawing.Point(0, 30); $ChkProfIncGlobal.Size = New-Object System.Drawing.Size(520, 24); $PnlFiltTop.Controls.Add($ChkProfIncGlobal)

$PnlFiltBot = New-Object System.Windows.Forms.Panel; $PnlFiltBot.Dock = "Bottom"; $PnlFiltBot.Height = 42; $PnlFiltBot.Padding = New-Object System.Windows.Forms.Padding(0, 10, 0, 0)
$BtnProfFAdd = New-Object System.Windows.Forms.Button; $BtnProfFAdd.Text = "+ Add Pattern"; $BtnProfFAdd.Location = New-Object System.Drawing.Point(0, 10); $BtnProfFAdd.Size = New-Object System.Drawing.Size(112, 28); Set-FlatButton $BtnProfFAdd; $PnlFiltBot.Controls.Add($BtnProfFAdd)
$BtnProfFEdit = New-Object System.Windows.Forms.Button; $BtnProfFEdit.Text = "Edit Selected"; $BtnProfFEdit.Location = New-Object System.Drawing.Point(118, 10); $BtnProfFEdit.Size = New-Object System.Drawing.Size(102, 28); Set-FlatButton $BtnProfFEdit; $PnlFiltBot.Controls.Add($BtnProfFEdit)
$BtnProfFRem = New-Object System.Windows.Forms.Button; $BtnProfFRem.Text = "- Remove"; $BtnProfFRem.Location = New-Object System.Drawing.Point(226, 10); $BtnProfFRem.Size = New-Object System.Drawing.Size(92, 28); Set-FlatButton $BtnProfFRem; $PnlFiltBot.Controls.Add($BtnProfFRem)
$BtnProfFReset = New-Object System.Windows.Forms.Button; $BtnProfFReset.Text = "Reset Defaults"; $BtnProfFReset.Location = New-Object System.Drawing.Point(324, 10); $BtnProfFReset.Size = New-Object System.Drawing.Size(112, 28); Set-FlatButton $BtnProfFReset; $PnlFiltBot.Controls.Add($BtnProfFReset)
$BtnProfFGlobal = New-Object System.Windows.Forms.Button; $BtnProfFGlobal.Text = "Edit Global Filters..."; $BtnProfFGlobal.Location = New-Object System.Drawing.Point(448, 10); $BtnProfFGlobal.Size = New-Object System.Drawing.Size(145, 28); Set-FlatButton $BtnProfFGlobal; $PnlFiltBot.Controls.Add($BtnProfFGlobal)

$LbxProfFilters = New-Object System.Windows.Forms.ListBox; $LbxProfFilters.Dock = "Fill"; $LbxProfFilters.IntegralHeight = $false; $LbxProfFilters.BorderStyle = "FixedSingle"
$CardFilters.Controls.Add($LbxProfFilters)
$CardFilters.Controls.Add($PnlFiltBot)
$CardFilters.Controls.Add($PnlFiltTop)
$LbxProfFilters.BringToFront()

# Card 5: Windows Task Scheduler Integration
$CardSchedule = New-Object System.Windows.Forms.Panel; $CardSchedule.Dock = "Fill"; $CardSchedule.Visible = $false; $CardSchedule.Padding = New-Object System.Windows.Forms.Padding(16); $PnlEditorCards.Controls.Add($CardSchedule)
$lblSchedHdr = New-Object System.Windows.Forms.Label; $lblSchedHdr.Text = "Windows Task Scheduler (Headless -RunProfile Automation)"; $lblSchedHdr.Font = New-Object System.Drawing.Font("Segoe UI", 12, [System.Drawing.FontStyle]::Bold); $lblSchedHdr.Location = New-Object System.Drawing.Point(16, 14); $lblSchedHdr.AutoSize = $true; $CardSchedule.Controls.Add($lblSchedHdr)

$lblSFreq = New-Object System.Windows.Forms.Label; $lblSFreq.Text = "Schedule Frequency:"; $lblSFreq.Font = $BoldFont; $lblSFreq.Location = New-Object System.Drawing.Point(16, 62); $lblSFreq.AutoSize = $true; $CardSchedule.Controls.Add($lblSFreq)
$CmbSchedFreq = New-Object System.Windows.Forms.ComboBox; $CmbSchedFreq.Location = New-Object System.Drawing.Point(180, 59); $CmbSchedFreq.Size = New-Object System.Drawing.Size(220, 24); $CmbSchedFreq.DropDownStyle = "DropDownList"; $CmbSchedFreq.FlatStyle = "Flat"; [void]$CmbSchedFreq.Items.AddRange(@("Manual (No Schedule)", "Hourly", "Daily", "Weekly", "At Logon")); $CmbSchedFreq.SelectedIndex = 0; $CardSchedule.Controls.Add($CmbSchedFreq)

$lblSTime = New-Object System.Windows.Forms.Label; $lblSTime.Text = "Start Time (24h HH:mm):"; $lblSTime.Font = $BoldFont; $lblSTime.Location = New-Object System.Drawing.Point(16, 102); $lblSTime.AutoSize = $true; $CardSchedule.Controls.Add($lblSTime)
$TxtSchedTime = New-Object System.Windows.Forms.TextBox; $TxtSchedTime.Location = New-Object System.Drawing.Point(180, 99); $TxtSchedTime.Size = New-Object System.Drawing.Size(90, 24); $TxtSchedTime.Text = "02:00"; $TxtSchedTime.BorderStyle = "FixedSingle"; $CardSchedule.Controls.Add($TxtSchedTime)

$lblSDays = New-Object System.Windows.Forms.Label; $lblSDays.Text = "Weekly Days:"; $lblSDays.Font = $BoldFont; $lblSDays.Location = New-Object System.Drawing.Point(16, 142); $lblSDays.AutoSize = $true; $CardSchedule.Controls.Add($lblSDays)
$DayCheckboxes = @{}
$dayList = @("MON","TUE","WED","THU","FRI","SAT","SUN")
for ($di = 0; $di -lt $dayList.Count; $di++) {
    $cbDay = New-Object System.Windows.Forms.CheckBox
    $cbDay.Text = $dayList[$di]; $cbDay.AutoSize = $true
    $cbDay.Location = New-Object System.Drawing.Point((180 + ($di * 62)), 140)
    $cbDay.Checked = ($di -lt 5)
    $CardSchedule.Controls.Add($cbDay)
    $DayCheckboxes[$dayList[$di]] = $cbDay
}

$BtnSchedApply = New-Object System.Windows.Forms.Button; $BtnSchedApply.Text = "Apply Windows Schedule"; $BtnSchedApply.Font = $BoldFont; $BtnSchedApply.Location = New-Object System.Drawing.Point(16, 188); $BtnSchedApply.Size = New-Object System.Drawing.Size(190, 30); Set-FlatButton $BtnSchedApply; $CardSchedule.Controls.Add($BtnSchedApply)
$BtnSchedRemove = New-Object System.Windows.Forms.Button; $BtnSchedRemove.Text = "Remove Schedule"; $BtnSchedRemove.Location = New-Object System.Drawing.Point(216, 188); $BtnSchedRemove.Size = New-Object System.Drawing.Size(140, 30); Set-FlatButton $BtnSchedRemove; $CardSchedule.Controls.Add($BtnSchedRemove)
$LblSchedStatus = New-Object System.Windows.Forms.Label; $LblSchedStatus.Text = "Current Task Scheduler Status: Not scheduled (Manual)"; $LblSchedStatus.Location = New-Object System.Drawing.Point(16, 236); $LblSchedStatus.Size = New-Object System.Drawing.Size(680, 60); $CardSchedule.Controls.Add($LblSchedStatus)

$TvProfileNav.Add_AfterSelect({
    param($sender, $e)
    $key = $e.Node.Name
    $CardGeneral.Visible = ($key -eq "General")
    $CardEndpoints.Visible = ($key -eq "Endpoints")
    $CardSyncRules.Visible = ($key -eq "SyncRules")
    $CardFilters.Visible = ($key -eq "Filters")
    $CardSchedule.Visible = ($key -eq "Schedule")
    if ($key -eq "Endpoints") {
        try {
            $SplitBrowsers.SplitterDistance = [math]::Floor($SplitBrowsers.Width / 2)
            if ($Global:SplitSrc) {
                $idealDist = [math]::Max(180, [math]::Floor(($Global:SplitSrc.Height + 60) / 2))
                $Global:SplitSrc.SplitterDistance = $idealDist
            }
        } catch {}
    }
})

$CmbProfSyncMode.Add_SelectedIndexChanged({
    $idx = $CmbProfSyncMode.SelectedIndex
    if ($idx -eq 0) {
        $LblSyncModeInfo.Text = "Backup (Additive Copy): Copies new and modified files from Source to Destination. Destination files are never deleted."
        $LblMirrorWarn.Visible = $false
        $NumMaxDelete.Enabled = $false; $CmbConflictPolicy.Enabled = $false; $ChkForceResync.Enabled = $false
    } elseif ($idx -eq 1) {
        $LblSyncModeInfo.Text = "Mirror (Exact Clone): Makes Destination match Source exactly, DELETING extra destination files not present in Source."
        $LblMirrorWarn.Text = "WARNING: Mirror mode deletes unmatched files at the Destination. Preview with 'Simulated Run' first."
        $LblMirrorWarn.Visible = $true
        $NumMaxDelete.Enabled = $true; $CmbConflictPolicy.Enabled = $false; $ChkForceResync.Enabled = $false
    } elseif ($idx -eq 2) {
        $LblSyncModeInfo.Text = "Move (Delete Source): Copies files via Rclone, verifies transfer, and DELETES source files after successful copy."
        $LblMirrorWarn.Text = "WARNING: Move mode deletes transferred files from the Source after verification."
        $LblMirrorWarn.Visible = $true
        $NumMaxDelete.Enabled = $false; $CmbConflictPolicy.Enabled = $false; $ChkForceResync.Enabled = $false
    } else {
        $LblSyncModeInfo.Text = "2-Way Sync (Bidirectional): Synchronizes changes in BOTH directions via rclone bisync using state tracking and conflict rules."
        $LblMirrorWarn.Text = "NOTE: First 2-Way Sync run initializes a baseline (--resync). Forces Rclone engine automatically."
        $LblMirrorWarn.Visible = $true
        $NumMaxDelete.Enabled = $true; $CmbConflictPolicy.Enabled = $true; $ChkForceResync.Enabled = $true
    }
})

# --- INITIALIZE UI STYLES ---
$AllDropdowns = @($CmbGroupFilter, $CmbProfGroup, $CmbProfSyncMode, $CmbProfEngine, $CmbProfThreads, $CmbConflictPolicy, $CmbSchedFreq, $CmbSrcProvider, $CmbSrcAuthType, $CmbSrcProjList, $CmbSrcBucList, $CmbDstProvider, $CmbDstAuthType, $CmbDstProjList, $CmbDstBucList, $CmbSort, $CmbSrcSort)
foreach ($cb in $AllDropdowns) { if ($cb) { $cb.FlatStyle = "Flat" } }

function Update-Theme {
    $bg = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::FromArgb(255, 30, 30, 30) } else { [System.Drawing.Color]::WhiteSmoke }
    $fg = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::White } else { [System.Drawing.Color]::Black }
    $panelBg = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::FromArgb(255, 45, 45, 48) } else { [System.Drawing.Color]::LightGray }
    $inputBg = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::FromArgb(255, 37, 37, 38) } else { [System.Drawing.Color]::White }
    $dropdownBg = [System.Drawing.ColorTranslator]::FromHtml("#E0E0E0"); $dropdownFg = [System.Drawing.Color]::Black
    $gridLine = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::FromArgb(255, 65, 65, 70) } else { [System.Drawing.Color]::Gainsboro }
    $selBg = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::FromArgb(255, 51, 102, 153) } else { [System.Drawing.Color]::LightSteelBlue }

    $Form.BackColor = $bg; $Form.ForeColor = $fg
    $ProfileEditorForm.BackColor = $bg; $ProfileEditorForm.ForeColor = $fg
    $PQueueBar.BackColor = $bg; $PQueueBar.ForeColor = $fg
    $PLogTop.BackColor = $bg; $PLogTop.ForeColor = $fg
    $PnlEditorBottom.BackColor = $bg; $PnlEditorBottom.ForeColor = $fg
    $MainMenu.BackColor = $panelBg; $MainMenu.ForeColor = $fg
    $MainToolbar.BackColor = $panelBg; $MainToolbar.ForeColor = $fg
    $StatusBar.BackColor = $panelBg; $StatusBar.ForeColor = $fg
    foreach ($it in $MainMenu.Items) { $it.ForeColor = $fg }
    foreach ($it in $MainToolbar.Items) { $it.ForeColor = $fg }
    $TbTheme.Text = if ($Global:AppSettings.IsDarkMode) { "Dark: ON" } else { "Dark: OFF" }

    if ($PnlActiveTransfer) {
        $PnlActiveTransfer.BackColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::FromArgb(255, 22, 48, 72) } else { [System.Drawing.Color]::FromArgb(255, 219, 234, 254) }
        $LblActiveTransfer.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::Cyan } else { [System.Drawing.Color]::Navy }
    }
    foreach ($c in @($CardGeneral, $CardEndpoints, $CardSyncRules, $CardFilters, $CardSchedule, $TabLive, $TabRaw, $PFilterBar)) {
        if ($c) { $c.BackColor = $bg; $c.ForeColor = $fg }
    }
    foreach ($inp in @($TxtProfileSearch, $TxtProfName, $TxtTaskName, $TxtLogSearch, $TxtSchedTime, $ChkExclusions, $LbxSrcDir, $LbxDstDir, $LbxProfFilters, $TvProfileNav)) {
        if ($inp) { $inp.BackColor = $inputBg; $inp.ForeColor = $fg }
    }
    $RtbLog.BackColor = if ($Global:AppSettings.IsDarkMode) { "Black" } else { "White" }
    $RtbLog.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightGray" } else { "Black" }

    foreach ($dgv in @($DgvProfiles, $DgvDetails)) {
        if ($dgv) {
            $dgv.BackgroundColor = $inputBg
            $dgv.GridColor = $gridLine
            $dgv.DefaultCellStyle.BackColor = $inputBg
            $dgv.DefaultCellStyle.ForeColor = $fg
            $dgv.DefaultCellStyle.SelectionBackColor = $selBg
            $dgv.DefaultCellStyle.SelectionForeColor = $fg
            $dgv.EnableHeadersVisualStyles = $false
            $dgv.ColumnHeadersDefaultCellStyle.BackColor = $panelBg
            $dgv.ColumnHeadersDefaultCellStyle.ForeColor = $fg
        }
    }

    foreach ($cb in $AllDropdowns) { if ($cb) { $cb.BackColor = $dropdownBg; $cb.ForeColor = $dropdownFg } }
    
    $ThemeBtns = @($BtnSettings, $BtnQueueAdd, $BtnQueueUp, $BtnQueueDown, $BtnQueueNext, $BtnQueueRemove, $BtnSimRun, $BtnOpenLog, $BtnOpenCsv, $BtnOpenTxt, $BtnProfSaveQueue, $BtnProfCancel, $BtnProfFAdd, $BtnProfFEdit, $BtnProfFRem, $BtnProfFReset, $BtnProfFGlobal, $BtnSchedApply, $BtnSchedRemove, $BtnSrcSignOut, $BtnSrcLoc, $BtnSrcFilter, $BtnDstSignOut, $BtnDstLoc, $BtnDstRef, $BtnDstNewF, $BtnCheckAll, $BtnUncheckAll)
    foreach ($btn in $ThemeBtns) { if($btn) { $btn.BackColor = $panelBg; $btn.ForeColor = $fg } }
    foreach ($ab in @($BtnSrcAuth, $BtnDstAuth)) {
        if ($ab) {
            $ab.BackColor = [System.Drawing.Color]::FromArgb(37, 99, 235)
            $ab.ForeColor = [System.Drawing.Color]::White
            $ab.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(59, 130, 246)
        }
    }
}
Update-Theme

# --- BACKEND HELPERS ---
function Log-Message([string]$msg, [string]$color = "LightGray") {
    if ($null -eq $Global:FullLogLines) { $Global:FullLogLines = New-Object System.Collections.ArrayList }
    $normalized = ($msg -replace "`r`n", "`n" -replace "`r", "`n")
    foreach ($subLine in ($normalized -split "`n")) {
        if ($Global:EventStore) { $Global:EventStore.WriteRawLine($subLine) }
        [void]$Global:FullLogLines.Add($subLine)
        if ($Global:FullLogLines.Count -gt 400) { $Global:FullLogLines.RemoveAt(0) }
    }
    $RtbLog.SelectionStart = $RtbLog.TextLength
    if (-not $Global:AppSettings.IsDarkMode -and $color -eq "LightGray") { $color = "Black" }
    if (-not $Global:AppSettings.IsDarkMode -and $color -eq "White") { $color = "DarkGray" }
    $RtbLog.SelectionColor = [System.Drawing.Color]::$color
    $RtbLog.AppendText("$normalized`n"); $RtbLog.ScrollToCaret()
    if ($RtbLog.Lines.Count -gt 150) {
        $excess = $RtbLog.Lines.Count - 150
        $cutPos = $RtbLog.GetFirstCharIndexFromLine($excess)
        if ($cutPos -gt 0) {
            $RtbLog.ReadOnly = $false
            $RtbLog.Select(0, $cutPos)
            $RtbLog.SelectedText = ""
            $RtbLog.ReadOnly = $true
        }
    }
}

$Global:ActiveStoreRef = $Global:EventStore

function Refresh-DetailsGrid([bool]$scrollToBottom = $false) {
    $store = if ($Global:ActiveStoreRef) { $Global:ActiveStoreRef } else { $Global:EventStore }
    if (-not $DgvDetails -or -not $store) { return }
    $Global:FilteredEvents = $store.BuildFilteredView($ChkShowCopied.Checked, $ChkShowSkipped.Checked, $ChkShowFailed.Checked, $TxtLogSearch.Text.Trim())
    $activeJob = if ($Global:SelectedProfileId -and $Global:ActiveJobs.ContainsKey($Global:SelectedProfileId)) { $Global:ActiveJobs[$Global:SelectedProfileId] } else { $null }
    if ($activeJob -and $activeJob.ActiveTransfers -and $activeJob.ActiveTransfers.Count -gt 0) {
        $searchQ = $TxtLogSearch.Text.Trim().ToLowerInvariant()
        $bannerParts = New-Object System.Collections.ArrayList
        foreach ($at in $activeJob.ActiveTransfers) {
            $atName = if ($at.name) { [string]$at.name } else { "" }
            if ([string]::IsNullOrWhiteSpace($atName)) { continue }
            $atBytes = if ($null -ne $at.bytes) { [long]$at.bytes } else { 0 }
            $atSize  = if ($null -ne $at.size) { [long]$at.size } else { 0 }
            $atPct   = if ($null -ne $at.percentage) { [int]$at.percentage } elseif ($atSize -gt 0) { [math]::Min(99, [math]::Round(($atBytes / $atSize) * 100)) } else { 0 }
            $atSpd   = if ($null -ne $at.speed -and [double]$at.speed -gt 0) { [DataTransferTool.TransferEventStore]::FormatBytes([long]$at.speed) + "/s" } else { $activeJob.LastSpeed }
            $szDisp  = if ($atSize -gt 0) { "$([DataTransferTool.TransferEventStore]::FormatBytes($atBytes)) / $([DataTransferTool.TransferEventStore]::FormatBytes($atSize))" } else { [DataTransferTool.TransferEventStore]::FormatBytes($atBytes) }
            $shortNm = if ($atName.Length -gt 48) { "..." + $atName.Substring($atName.Length - 45) } else { $atName }
            [void]$bannerParts.Add("[$atPct%] $shortNm ($szDisp @ $atSpd)")
            if ([string]::IsNullOrEmpty($searchQ) -or $atName.ToLowerInvariant().IndexOf($searchQ, [System.StringComparison]::Ordinal) -ge 0) {
                $evLive = New-Object DataTransferTool.TransferEvent
                $evLive.Time = "LIVE"
                $evLive.Status = "TRANSFERRING"
                $evLive.File = $atName
                $evLive.SizeBytes = $atSize
                $evLive.SizeHuman = $szDisp
                $evLive.Speed = $atSpd
                $evLive.Reason = "Transferring ($atPct%)"
                [void]$Global:FilteredEvents.Add($evLive)
            }
        }
        if ($PnlActiveTransfer) {
            $PnlActiveTransfer.Visible = ($bannerParts.Count -gt 0)
            $maxT = if ($activeJob.Plan -and $activeJob.Plan.PSObject.Properties['EffectiveThreads'] -and $activeJob.Plan.EffectiveThreads -gt 0) { $activeJob.Plan.EffectiveThreads } else { [int]$Global:AppSettings.TransferThreads }
            $LblActiveTransfer.Text = "Threads: $($bannerParts.Count)/$maxT active  |  " + ($bannerParts -join "   |   ")
        }
    } elseif ($activeJob -and -not $activeJob.IsPaused -and $activeJob.Copied -eq 0 -and $activeJob.BytesTransferred -eq 0) {
        $chkCnt = if ($activeJob.PSObject.Properties['StatsChecks']) { [long]$activeJob.StatsChecks } else { 0 }
        $chkTot = if ($activeJob.PSObject.Properties['StatsTotalChecks']) { [long]$activeJob.StatsTotalChecks } else { 0 }
        $elStr = if ($activeJob.PSObject.Properties['Stopwatch'] -and $activeJob.Stopwatch) { $activeJob.Stopwatch.Elapsed.ToString("hh\:mm\:ss") } else { "00:00:00" }
        $chkList = if ($activeJob.PSObject.Properties['CheckingItems'] -and $activeJob.CheckingItems) { @($activeJob.CheckingItems) } else { @() }
        $chkSummary = if ($chkTot -gt 0) { "$chkCnt / $chkTot checked" } else { "$chkCnt checked" }
        if ($chkList.Count -gt 0) {
            $previewStr = ($chkList | Select-Object -First 2) -join "  |  "
            if ($PnlActiveTransfer) { $PnlActiveTransfer.Visible = $true; $LblActiveTransfer.Text = "Scanning / Comparing ($chkSummary | $elStr)  |  $previewStr" }
            foreach ($ci in ($chkList | Select-Object -First 8)) {
                $evScan = New-Object DataTransferTool.TransferEvent
                $evScan.Time = "SCAN"
                $evScan.Status = "SCANNING"
                $evScan.File = [string]$ci
                $evScan.SizeBytes = 0
                $evScan.SizeHuman = ""
                $evScan.Speed = ""
                $evScan.Reason = "Comparing source vs destination ($chkSummary)"
                [void]$Global:FilteredEvents.Add($evScan)
            }
        } else {
            if ($PnlActiveTransfer) { $PnlActiveTransfer.Visible = $true; $LblActiveTransfer.Text = "Scanning Source & Destination directories (--fast-list)...  |  $chkSummary  |  Elapsed: $elStr" }
            $evScan = New-Object DataTransferTool.TransferEvent
            $evScan.Time = "SCAN"
            $evScan.Status = "SCANNING"
            $evScan.File = "(Directory Scan & Comparison)"
            $evScan.SizeBytes = 0
            $evScan.SizeHuman = ""
            $evScan.Speed = ""
            $evScan.Reason = "Scanning directories and comparing existing files ($chkSummary | Elapsed $elStr)"
            [void]$Global:FilteredEvents.Add($evScan)
        }
    } elseif ($activeJob -and -not $activeJob.IsPaused -and (($activeJob.TotalBytes -gt 0 -and $activeJob.BytesTransferred -lt $activeJob.TotalBytes) -or ($activeJob.LastSpeed -and $activeJob.LastSpeed -ne "N/A"))) {
        $pmLive = Get-JobProgressMetrics $activeJob
        $elStr = if ($activeJob.PSObject.Properties['Stopwatch'] -and $activeJob.Stopwatch) { $activeJob.Stopwatch.Elapsed.ToString("hh\:mm\:ss") } else { "00:00:00" }
        $szDisp = if ($activeJob.TotalBytes -gt 0) { "$([DataTransferTool.TransferEventStore]::FormatBytes($activeJob.BytesTransferred)) / $([DataTransferTool.TransferEventStore]::FormatBytes($activeJob.TotalBytes))" } else { [DataTransferTool.TransferEventStore]::FormatBytes($activeJob.BytesTransferred) }
        $spdDisp = if ($activeJob.LastSpeed -and $activeJob.LastSpeed -ne "N/A") { $activeJob.LastSpeed } else { "Active" }
        if ($PnlActiveTransfer) {
            $PnlActiveTransfer.Visible = $true
            $LblActiveTransfer.Text = "Active Transfer ($($pmLive.Percent)% | $szDisp @ $spdDisp$($pmLive.EtaText) | Elapsed: $elStr)  |  Uploading / finalizing in background..."
        }
        $evLiveFb = New-Object DataTransferTool.TransferEvent
        $evLiveFb.Time = "LIVE"
        $evLiveFb.Status = "TRANSFERRING"
        $evLiveFb.File = "(Active Background Transfer)"
        $evLiveFb.SizeBytes = $activeJob.TotalBytes
        $evLiveFb.SizeHuman = $szDisp
        $evLiveFb.Speed = $spdDisp
        $evLiveFb.Reason = "Transferring / finalizing ($($pmLive.Percent)%$($pmLive.EtaText))"
        [void]$Global:FilteredEvents.Add($evLiveFb)
    } else {
        if ($PnlActiveTransfer) { $PnlActiveTransfer.Visible = $false; $LblActiveTransfer.Text = "" }
    }
    $DgvDetails.RowCount = $Global:FilteredEvents.Count
    $DgvDetails.Invalidate()
    if ($scrollToBottom -and $Global:FilteredEvents.Count -gt 0 -and $TabLogs.SelectedTab -eq $TabLive) {
        try { $DgvDetails.FirstDisplayedScrollingRowIndex = $Global:FilteredEvents.Count - 1 } catch {}
    }
    $bytesStr = [DataTransferTool.TransferEventStore]::FormatBytes($store.TotalBytesCopied)
    $skippedDisp = [long]$store.SkippedCount
    if ($activeJob -and $activeJob.PSObject.Properties['StatsChecks'] -and [long]$activeJob.StatsChecks -gt 0) {
        $chkUnchanged = [math]::Max([long]0, ([long]$activeJob.StatsChecks - [long]$activeJob.Copied - [long]$activeJob.Failed))
        if ($chkUnchanged -gt $skippedDisp) { $skippedDisp = $chkUnchanged }
    }
    $LblEventStats.Text = "Showing: $($Global:FilteredEvents.Count) (of $($store.TotalEvents)) | Copied: $($store.CopiedCount) ($bytesStr) | Skipped/Unchanged: $skippedDisp | Failed: $($store.FailedCount)"
    $store.Dirty = $false
}

$ChkShowCopied.Add_CheckedChanged({ Refresh-DetailsGrid $false })
$ChkShowSkipped.Add_CheckedChanged({ Refresh-DetailsGrid $false })
$ChkShowFailed.Add_CheckedChanged({ Refresh-DetailsGrid $false })
$TxtLogSearch.Add_TextChanged({ Refresh-DetailsGrid $false })

function Update-ProfileReportHistoryManifest {
    param(
        [string]$HtmlPath,
        [string]$TaskName,
        [string]$RunType = "Run",
        [string]$Status = "Completed",
        [long]$CopiedCount = 0,
        [long]$FailedCount = 0
    )
    if ([string]::IsNullOrWhiteSpace($HtmlPath)) { return "[]" }
    try {
        $dir = [System.IO.Path]::GetDirectoryName($HtmlPath)
        $curFile = [System.IO.Path]::GetFileName($HtmlPath)
        $cleanName = $TaskName -replace '[\\/:*?"<>|]', '_'
        if ([string]::IsNullOrWhiteSpace($dir) -or [string]::IsNullOrWhiteSpace($cleanName)) { return "[]" }
        $manifestPath = Join-Path $dir "${cleanName}_history.js"

        $byFile = @{}
        if ([System.IO.File]::Exists($manifestPath)) {
            try {
                $rawJs = [System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8).Trim()
                $eqIdx = $rawJs.IndexOf('=')
                if ($eqIdx -ge 0) {
                    $jsonPart = $rawJs.Substring($eqIdx + 1).Trim().TrimEnd(';')
                    $parsed = $jsonPart | ConvertFrom-Json
                    foreach ($item in @($parsed)) {
                        if ($item -and $item.file -and [System.IO.File]::Exists((Join-Path $dir $item.file))) {
                            $byFile[$item.file.ToLowerInvariant()] = [ordered]@{
                                file = [string]$item.file
                                label = [string]$item.label
                                sortKey = if ($item.PSObject.Properties['sortKey']) { [string]$item.sortKey } else { [string]$item.file }
                            }
                        }
                    }
                }
            } catch {}
        }

        # Auto-discover any existing historical HTML reports for this profile in the log directory
        if ([System.IO.Directory]::Exists($dir)) {
            foreach ($fPath in [System.IO.Directory]::GetFiles($dir, "${cleanName}_*.html")) {
                $fn = [System.IO.Path]::GetFileName($fPath)
                $key = $fn.ToLowerInvariant()
                if (-not $byFile.ContainsKey($key)) {
                    $fi = New-Object System.IO.FileInfo($fPath)
                    $tsLbl = $fi.LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss")
                    $tagLbl = if ($fn -match '_retry\.html$') { "Retry Failed" } elseif ($fn -match '_resume\.html$') { "Resume" } else { "Transfer Run" }
                    $byFile[$key] = [ordered]@{
                        file = $fn
                        label = "$tsLbl - $tagLbl"
                        sortKey = $fi.LastWriteTime.ToString("yyyyMMddHHmmss") + "_" + $fn
                    }
                }
            }
        }

        $nowTs = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $nowSort = (Get-Date -Format "yyyyMMddHHmmss") + "_" + $curFile
        $rt = if ([string]::IsNullOrWhiteSpace($RunType)) { "Run" } else { $RunType }
        $curLabel = "$nowTs - $rt ($Status | Copied: $CopiedCount, Failed: $FailedCount)"
        $byFile[$curFile.ToLowerInvariant()] = [ordered]@{
            file = $curFile
            label = $curLabel
            sortKey = $nowSort
        }

        $sorted = @($byFile.Values | Sort-Object -Property sortKey -Descending)
        $jsonArr = if ($sorted.Count -eq 0) {
            "[]"
        } elseif ($sorted.Count -eq 1) {
            "[" + ($sorted[0] | ConvertTo-Json -Compress) + "]"
        } else {
            ($sorted | ConvertTo-Json -Compress)
        }
        [System.IO.File]::WriteAllText($manifestPath, ("window.DTT_REPORT_HISTORY=" + $jsonArr + ";"), (New-Object System.Text.UTF8Encoding $false))
        return $jsonArr
    } catch {
        return "[]"
    }
}

function Write-HtmlAuditReport {
    param(
        [string]$HtmlPath,
        [string]$CsvPath,
        [string]$TxtPath,
        [string]$TaskName,
        [string]$Status,
        [string]$EngineName,
        [string]$SourceDesc,
        [string]$DestDesc,
        [string]$DurationStr,
        [string]$AvgSpeed,
        [int]$ExitCode,
        [int]$ResumeCount,
        [long]$TotalSourceItems,
        [long]$CopiedCount,
        [long]$SkippedCount,
        [long]$FailedCount,
        [long]$TotalBytesCopied,
        $Store = $null,
        [string]$RunType = "Full Run"
    )
    if ([string]::IsNullOrWhiteSpace($HtmlPath)) { return }
    $evStore = if ($Store) { $Store } else { $Global:EventStore }
    $enc = [System.Net.WebUtility]
    $eTask = $enc::HtmlEncode($TaskName)
    $eStatus = $enc::HtmlEncode($Status)
    $eRunType = $enc::HtmlEncode($RunType)
    $eEngine = $enc::HtmlEncode($EngineName)
    $eSrc = $enc::HtmlEncode($SourceDesc)
    $eDst = $enc::HtmlEncode($DestDesc)
    $eBytes = [DataTransferTool.TransferEventStore]::FormatBytes($TotalBytesCopied)
    $badgeClass = if ($Status -eq "Completed") { "ok" } elseif ($Status -eq "Running") { "run" } elseif ($Status -eq "Paused" -or $Status -eq "Aborted") { "warn" } else { "err" }
    $csvUri = if ($CsvPath) { "file:///" + ($CsvPath -replace '\\', '/') } else { "" }
    $txtUri = if ($TxtPath) { "file:///" + ($TxtPath -replace '\\', '/') } else { "" }
    $cleanName = $TaskName -replace '[\\/:*?"<>|]', '_'
    $curHtmlFile = [System.IO.Path]::GetFileName($HtmlPath)
    $histJsFile = "${cleanName}_history.js"
    $histFallbackJson = Update-ProfileReportHistoryManifest -HtmlPath $HtmlPath -TaskName $TaskName -RunType $RunType -Status $Status -CopiedCount $CopiedCount -FailedCount $FailedCount

    [long]$totalEvents = 0
    [long]$embeddedEvents = 0
    [bool]$isTruncated = $false
    [string]$readWarning = ""
    $failures = $null
    $htmlDir = [System.IO.Path]::GetDirectoryName($HtmlPath)
    if (-not [string]::IsNullOrWhiteSpace($htmlDir) -and -not [System.IO.Directory]::Exists($htmlDir)) {
        try { [System.IO.Directory]::CreateDirectory($htmlDir) | Out-Null } catch {}
    }
    $guidTag = [guid]::NewGuid().ToString("N")
    $payloadTmpPath = [System.IO.Path]::GetFullPath((Join-Path $env:TEMP "dtt_html_data_${guidTag}.tmp"))
    $htmlTmpPath = "${HtmlPath}.${guidTag}.tmp"
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    $writer = $null
    $uiPump = ($null -ne $Form -and $Form.IsHandleCreated -and (-not $Form.IsDisposed))
    $prevStatusText = if ($uiPump -and $null -ne $LblStatusRight) { $LblStatusRight.Text } else { $null }
    try {
        $expJob = $evStore.StartHtmlPayloadExport($CsvPath, $payloadTmpPath, 25000, 2000, ([long]16 * 1024 * 1024))
        $expSw = [System.Diagnostics.Stopwatch]::StartNew()
        $lastStatusMs = [long]-250
        while (-not $expJob.Done) {
            if ($uiPump) {
                if ($null -ne $LblStatusRight -and ($expSw.ElapsedMilliseconds - $lastStatusMs) -ge 250) {
                    $sc = $expJob.ScannedRows
                    $LblStatusRight.Text = if ($sc -gt 0) { "Generating HTML report ($($sc.ToString('N0')) rows scanned)..." } else { "Generating HTML report..." }
                    $lastStatusMs = $expSw.ElapsedMilliseconds
                }
                [System.Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 30
            } else {
                Start-Sleep -Milliseconds 25
            }
        }
        if (-not [string]::IsNullOrEmpty($expJob.FatalError)) {
            throw $expJob.FatalError
        }
        $totalEvents = $expJob.TotalRows
        $embeddedEvents = $expJob.EmbeddedRows
        $isTruncated = $expJob.Truncated
        $readWarning = $expJob.ReadWarning
        $failures = $expJob.Failures
        if ($null -eq $failures) { $failures = @() }

        $htmlFs = New-Object System.IO.FileStream($htmlTmpPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 65536)
        $writer = New-Object System.IO.StreamWriter($htmlFs, $utf8NoBom, 65536)

        $writer.WriteLine('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Transfer Report - ' + $eTask + '</title>')
        $writer.WriteLine('<script src="' + $enc::HtmlEncode($histJsFile) + '"></script>')
        $writer.WriteLine('<style>body{font-family:Segoe UI,Arial,sans-serif;margin:20px;background:#f4f6f9;color:#1f2937}.hdr{display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:12px;margin-bottom:8px}.hist-wrap{display:flex;align-items:center;gap:8px;background:#fff;border:1px solid #cbd5e1;border-radius:8px;padding:6px 10px;font-size:12px}.hist-wrap select{min-width:260px;max-width:460px;font-weight:600;color:#1f2937}h1{margin:0;font-size:22px}h2{margin:18px 0 8px;font-size:16px}.badge{display:inline-block;padding:3px 10px;border-radius:12px;font-size:12px;font-weight:700;color:#fff}.ok{background:#15803d}.run{background:#2563eb}.warn{background:#d97706}.err{background:#dc2626}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));gap:10px;margin:14px 0}.card{background:#fff;border:1px solid #e5e7eb;border-radius:8px;padding:10px 14px}.card.click{cursor:pointer;transition:border-color .15s}.card.click:hover{border-color:#2563eb}.card .k{font-size:11px;color:#6b7280;text-transform:uppercase}.card .v{font-size:18px;font-weight:700;margin-top:3px}.meta{background:#fff;border:1px solid #e5e7eb;border-radius:8px;padding:12px 16px;font-size:13px;line-height:1.6}.trunc{background:#fffbeb;border:1px solid #f59e0b;color:#92400e;border-radius:8px;padding:10px 14px;margin:12px 0;font-size:13px}details.errbox{background:#fff;border:1px solid #fecaca;border-radius:8px;padding:8px 12px;margin:12px 0}details.errbox summary{cursor:pointer;font-weight:700;color:#b91c1c;font-size:14px;padding:4px 0}.bar{margin:12px 0 8px;display:flex;gap:10px;align-items:center;flex-wrap:wrap;background:#fff;border:1px solid #e5e7eb;border-radius:8px;padding:10px 12px}.chkgrp{display:flex;gap:10px;align-items:center;font-size:12px;font-weight:600;padding-right:8px;border-right:1px solid #e5e7eb}.chkgrp label{display:inline-flex;align-items:center;gap:4px;cursor:pointer;white-space:nowrap}.pill{border:1px solid #cbd5e1;background:#fff;padding:4px 10px;border-radius:14px;cursor:pointer;font-size:12px;font-weight:600}.pill.active{background:#1d4ed8;color:#fff;border-color:#1d4ed8}input[type=search],select{padding:5px 10px;border:1px solid #cbd5e1;border-radius:6px;font-size:12px}input[type=search]{min-width:260px}.pager{display:flex;gap:8px;align-items:center;margin:8px 0;font-size:12px;flex-wrap:wrap}.pbtn{border:1px solid #cbd5e1;background:#fff;padding:4px 10px;border-radius:5px;cursor:pointer;font-size:12px}.pbtn:disabled{opacity:.45;cursor:default}table{width:100%;border-collapse:collapse;background:#fff;border:1px solid #e5e7eb;font-size:12px}th,td{padding:7px 10px;border-bottom:1px solid #e5e7eb;text-align:left;vertical-align:top}th{background:#f8fafc;position:sticky;top:0;z-index:1}th.sort{cursor:pointer;user-select:none}th.sort:hover{background:#e2e8f0}.col-nw{white-space:nowrap;width:1%;padding-left:12px;padding-right:16px}.col-path{min-width:260px;word-break:break-word}.s-COPIED{color:#15803d;font-weight:700}.s-SKIPPED{color:#6b7280;font-weight:600}.s-FAILED{color:#dc2626;font-weight:700}.s-WARNING{color:#d97706;font-weight:700}.arr{margin-left:4px;font-size:10px;color:#1d4ed8}</style></head><body>')
        $writer.WriteLine("<div class=`"hdr`"><h1>Data Transfer Audit Report: $eTask <span class=`"badge $badgeClass`">$eStatus</span></h1><div class=`"hist-wrap`" id=`"histWrap`" style=`"display:none`"><label for=`"histSel`"><b>Report History:</b></label><select id=`"histSel`" onchange=`"if(this.value &amp;&amp; this.value!==CUR_HTML) window.location.href=this.value;`"></select></div></div>")
        $writer.WriteLine("<div class=`"meta`"><b>Generated:</b> $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') &nbsp;|&nbsp; <b>Run Type:</b> $eRunType &nbsp;|&nbsp; <b>Engine:</b> $eEngine &nbsp;|&nbsp; <b>Exit Code:</b> $ExitCode &nbsp;|&nbsp; <b>Resume Sessions:</b> $ResumeCount<br><b>Source:</b> $eSrc<br><b>Destination:</b> $eDst<br><b>Audit Files:</b> <a href=`"$csvUri`">Full CSV Event Log</a> &nbsp;|&nbsp; <a href=`"$txtUri`">Raw Text Log</a> &nbsp;|&nbsp; <b>Total Retained Events:</b> $totalEvents &nbsp;|&nbsp; <b>Embedded in HTML:</b> $embeddedEvents</div>")
        $writer.WriteLine("<div class=`"grid`"><div class=`"card`"><div class=`"k`">Duration</div><div class=`"v`">$DurationStr</div></div><div class=`"card click`" title=`"Filter Copied Only`" onclick=`"quickMode('COPIED')`"><div class=`"k`">Copied</div><div class=`"v`" style=`"color:#15803d`">$CopiedCount ($eBytes)</div></div><div class=`"card click`" title=`"Filter Skipped Only`" onclick=`"quickMode('SKIPPED')`"><div class=`"k`">Skipped</div><div class=`"v`" style=`"color:#6b7280`">$SkippedCount</div></div><div class=`"card click`" title=`"Filter Failed / Warn Only`" onclick=`"quickMode('FAILED')`"><div class=`"k`">Failed</div><div class=`"v`" style=`"color:#dc2626`">$FailedCount</div></div><div class=`"card`"><div class=`"k`">Avg Speed</div><div class=`"v`">$($enc::HtmlEncode($AvgSpeed))</div></div><div class=`"card click`" title=`"Show All Objects`" onclick=`"quickMode('ALL')`"><div class=`"k`">Source Items</div><div class=`"v`">$TotalSourceItems</div></div></div>")

        if ($isTruncated -or -not [string]::IsNullOrEmpty($readWarning)) {
            $truncMsg = if (-not [string]::IsNullOrEmpty($readWarning)) {
                $enc::HtmlEncode($readWarning)
            } else {
                "Large transfer report truncated for memory &amp; browser safety: showing <b>$embeddedEvents</b> of <b>$totalEvents</b> retained events (all Errors &amp; Warnings up to 2,000 are preserved below). Open the <a href=`"$csvUri`">Full CSV Event Log</a> for complete history."
            }
            $writer.WriteLine("<div class=`"trunc`"><b>Notice:</b> $truncMsg</div>")
        }

        if ($failures.Count -gt 0) {
            $writer.WriteLine("<details class=`"errbox`"><summary>Errors &amp; Warnings ($($failures.Count)) &mdash; Click to expand</summary><table style=`"margin-top:8px`"><thead><tr><th class=`"col-nw`">Time</th><th class=`"col-nw`">Status</th><th class=`"col-path`">File / Object</th><th class=`"col-path`">Reason</th></tr></thead><tbody>")
            foreach ($f in $failures) {
                $writer.WriteLine("<tr><td class=`"col-nw`">$($enc::HtmlEncode($f.Time))</td><td class=`"col-nw s-$($f.Status)`">$($enc::HtmlEncode($f.Status))</td><td class=`"col-path`">$($enc::HtmlEncode($f.File))</td><td class=`"col-path`">$($enc::HtmlEncode($f.Reason))</td></tr>")
            }
            $writer.WriteLine("</tbody></table></details>")
        }

        $jsCurHtml = ($curHtmlFile | ConvertTo-Json -Compress)
        $detailHeading = if ($isTruncated) { "Transfer Event Details (Sampled $embeddedEvents of $totalEvents Events + Errors)" } else { "Transfer Event Details (All Retained Objects)" }
        $writer.WriteLine("<h2>$detailHeading</h2>")
        $writer.WriteLine('<div class="bar"><div class="chkgrp"><label><input type="checkbox" id="cCop" checked onchange="syncChecks()"> Copied</label><label><input type="checkbox" id="cSkp" checked onchange="syncChecks()"> Skipped</label><label><input type="checkbox" id="cFail" checked onchange="syncChecks()"> Failed / Warn</label></div><button class="pill active" id="pillALL" onclick="quickMode(''ALL'')">All</button><button class="pill" id="pillCOPIED" onclick="quickMode(''COPIED'')">Copied Only</button><button class="pill" id="pillSKIPPED" onclick="quickMode(''SKIPPED'')">Skipped Only</button><button class="pill" id="pillFAILED" onclick="quickMode(''FAILED'')">Failed Only</button><input id="q" type="search" placeholder="Filter file path, reason, status, or time..." oninput="onQ()"><button class="pbtn" onclick="clearQ()">Clear</button><select id="ps" onchange="onPs()"><option value="250">250 / page</option><option value="500" selected>500 / page</option><option value="1000">1000 / page</option></select><span id="cnt" style="font-size:12px;color:#4b5563;font-weight:600"></span></div>')
        $writer.WriteLine('<div class="pager"><button class="pbtn" id="pFirst" onclick="go(1)">&laquo; First</button><button class="pbtn" id="pPrev" onclick="go(pg-1)">&lsaquo; Prev</button><span id="pInfo"></span><button class="pbtn" id="pNext" onclick="go(pg+1)">Next &rsaquo;</button><button class="pbtn" id="pLast" onclick="go(maxPg)">Last &raquo;</button></div>')
        $writer.WriteLine('<table id="tbl"><thead><tr><th class="col-nw sort" onclick="sortBy(0)">Time<span class="arr" id="a0"></span></th><th class="col-nw sort" onclick="sortBy(1)">Status<span class="arr" id="a1"></span></th><th class="col-path sort" onclick="sortBy(2)">File / Object<span class="arr" id="a2"></span></th><th class="col-nw sort" onclick="sortBy(3)">Size<span class="arr" id="a3"></span></th><th class="col-nw sort" onclick="sortBy(4)">Speed<span class="arr" id="a4"></span></th><th class="col-path sort" onclick="sortBy(5)">Reason<span class="arr" id="a5"></span></th></tr></thead><tbody id="tb"></tbody></table>')
        $writer.Write('<script>var CUR_HTML=' + $jsCurHtml + ';var HIST_FALLBACK=' + $histFallbackJson + ';(function(){var h=(window.DTT_REPORT_HISTORY&&window.DTT_REPORT_HISTORY.length)?window.DTT_REPORT_HISTORY:HIST_FALLBACK;if(!h||!h.length)return;var sel=document.getElementById("histSel"),wrap=document.getElementById("histWrap");if(!sel||!wrap)return;var found=false;for(var i=0;i<h.length;i++){var o=document.createElement("option");o.value=h[i].file;o.textContent=h[i].label;if(h[i].file===CUR_HTML){o.selected=true;found=true;}sel.appendChild(o);}if(!found&&CUR_HTML){var o2=document.createElement("option");o2.value=CUR_HTML;o2.textContent=CUR_HTML+" (Current)";o2.selected=true;sel.insertBefore(o2,sel.firstChild);}wrap.style.display="flex";})();var DATA=[')

        if ([System.IO.File]::Exists($payloadTmpPath)) {
            $pFs = New-Object System.IO.FileStream($payloadTmpPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read, 65536)
            $pReader = New-Object System.IO.StreamReader($pFs, $utf8NoBom, $false, 65536)
            try {
                $charBuf = New-Object char[] 32768
                while (($charsRead = $pReader.Read($charBuf, 0, $charBuf.Length)) -gt 0) {
                    $writer.Write($charBuf, 0, $charsRead)
                }
            } finally {
                $pReader.Dispose()
                $pFs.Dispose()
            }
        }

        $writer.WriteLine('];var q="",pg=1,ps=500,filt=DATA,maxPg=1,sortCol=-1,sortAsc=true;function esc(s){return String(s||"").replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;");}function parseNum(s){var m=String(s||"").match(/([\d.]+)\s*(TB|GB|MB|KB|B)/i);if(!m)return -1;var v=parseFloat(m[1]),u=m[2].toUpperCase();var mult={B:1,KB:1024,MB:1048576,GB:1073741824,TB:1099511627776}[u]||1;return v*mult;}function updatePills(){var c=document.getElementById("cCop").checked,s=document.getElementById("cSkp").checked,f=document.getElementById("cFail").checked;document.querySelectorAll(".pill").forEach(function(p){p.classList.remove("active")});if(c&&s&&f)document.getElementById("pillALL").classList.add("active");else if(c&&!s&&!f)document.getElementById("pillCOPIED").classList.add("active");else if(!c&&s&&!f)document.getElementById("pillSKIPPED").classList.add("active");else if(!c&&!s&&f)document.getElementById("pillFAILED").classList.add("active");}function quickMode(m){document.getElementById("cCop").checked=(m==="ALL"||m==="COPIED");document.getElementById("cSkp").checked=(m==="ALL"||m==="SKIPPED");document.getElementById("cFail").checked=(m==="ALL"||m==="FAILED");updatePills();rebuild();}function syncChecks(){updatePills();rebuild();}function sortBy(col){if(sortCol===col)sortAsc=!sortAsc;else{sortCol=col;sortAsc=true;}for(var i=0;i<6;i++){document.getElementById("a"+i).innerHTML=(i===sortCol)?(sortAsc?"&#9650;":"&#9660;"):"";}applySort();pg=1;render();}function applySort(){if(sortCol<0)return;var c=sortCol,d=sortAsc?1:-1;filt.sort(function(a,b){if(c===3||c===4){return (parseNum(a[c])-parseNum(b[c]))*d;}var sa=String(a[c]||"").toLowerCase(),sb=String(b[c]||"").toLowerCase();return sa<sb?-d:(sa>sb?d:0);});}function rebuild(){var c=document.getElementById("cCop").checked,s=document.getElementById("cSkp").checked,f=document.getElementById("cFail").checked,ql=q.toLowerCase();filt=[];for(var i=0;i<DATA.length;i++){var r=DATA[i],st=r[1];var ok=(st==="COPIED"&&c)||(st==="SKIPPED"&&s)||((st==="FAILED"||st==="WARNING")&&f);if(!ok)continue;if(ql&&(r[2].toLowerCase().indexOf(ql)<0&&r[5].toLowerCase().indexOf(ql)<0&&r[1].toLowerCase().indexOf(ql)<0&&r[0].toLowerCase().indexOf(ql)<0))continue;filt.push(r);}applySort();pg=1;render();}function render(){maxPg=Math.max(1,Math.ceil(filt.length/ps));if(pg>maxPg)pg=maxPg;if(pg<1)pg=1;var s=(pg-1)*ps,e=Math.min(filt.length,s+ps),h=[];for(var i=s;i<e;i++){var r=filt[i];h.push("<tr><td class=\"col-nw\">"+esc(r[0])+"</td><td class=\"col-nw s-"+esc(r[1])+"\">"+esc(r[1])+"</td><td class=\"col-path\">"+esc(r[2])+"</td><td class=\"col-nw\">"+esc(r[3])+"</td><td class=\"col-nw\">"+esc(r[4])+"</td><td class=\"col-path\">"+esc(r[5])+"</td></tr>");}document.getElementById("tb").innerHTML=h.join("");document.getElementById("cnt").textContent="Showing: "+filt.length.toLocaleString()+" of "+DATA.length.toLocaleString();document.getElementById("pInfo").textContent="Page "+pg+" of "+maxPg+" (Rows "+(filt.length?(s+1):0).toLocaleString()+"-"+e.toLocaleString()+")";document.getElementById("pFirst").disabled=(pg<=1);document.getElementById("pPrev").disabled=(pg<=1);document.getElementById("pNext").disabled=(pg>=maxPg);document.getElementById("pLast").disabled=(pg>=maxPg);}function onQ(){q=document.getElementById("q").value;rebuild();}function clearQ(){document.getElementById("q").value="";q="";rebuild();}function onPs(){ps=parseInt(document.getElementById("ps").value,10)||500;pg=1;render();}function go(n){pg=n;render();window.scrollTo(0,0);}render();</script></body></html>')
        $writer.Flush()
        $writer.Dispose()
        $writer = $null

        if ([System.IO.File]::Exists($HtmlPath)) {
            [System.IO.File]::Delete($HtmlPath)
        }
        [System.IO.File]::Move($htmlTmpPath, $HtmlPath)
        if ($totalEvents -ge 50000) {
            try {
                [System.Runtime.GCSettings]::LargeObjectHeapCompactionMode = [System.Runtime.GCLargeObjectHeapCompactionMode]::CompactOnce
                [System.GC]::Collect(2, [System.GCCollectionMode]::Optimized, $false)
            } catch {}
        }
    } catch {
        try { if ($writer) { $writer.Dispose(); $writer = $null } } catch {}
        try { if ([System.IO.File]::Exists($htmlTmpPath)) { [System.IO.File]::Delete($htmlTmpPath) } } catch {}
        throw
    } finally {
        if ($uiPump -and $null -ne $LblStatusRight -and $null -ne $prevStatusText) {
            try { $LblStatusRight.Text = $prevStatusText } catch {}
        }
        try { if ($writer) { $writer.Dispose(); $writer = $null } } catch {}
        try { if ([System.IO.File]::Exists($payloadTmpPath)) { [System.IO.File]::Delete($payloadTmpPath) } } catch {}
    }
}

function Get-LogTailPreview([string]$rawLog, [int]$maxLines = 200, [string]$logFilePath = "") {
    if ([string]::IsNullOrEmpty($rawLog)) { return "" }
    $lines = ($rawLog -replace "`r`n", "`n" -replace "`r", "`n") -split "`n"
    if ($lines.Count -le $maxLines) { return ($lines -join "`r`n") }
    $tail = $lines[($lines.Count - $maxLines)..($lines.Count - 1)]
    $hint = if (-not [string]::IsNullOrWhiteSpace($logFilePath)) { "... [Showing last $maxLines of $($lines.Count) lines. Click 'Open Log' for full file: $logFilePath] ..." } else { "... [Showing last $maxLines of $($lines.Count) lines] ..." }
    return ($hint + "`r`n" + ($tail -join "`r`n"))
}

function New-BrowserListItem([int]$Type, [string]$Name, [DateTime]$RawDate = [DateTime]::MinValue, [string]$DisplayString = $null) {
    if ([string]::IsNullOrWhiteSpace($DisplayString)) {
        if ($Type -eq -1) {
            $DisplayString = ".. [Go Up] | ---"
        } elseif ($Type -eq 0) {
            $dateStr = if ($RawDate -ne [DateTime]::MinValue) { $RawDate.ToString("yyyy-MM-dd HH:mm") } else { "---" }
            $DisplayString = ("[DIR]  {0,-30} | {1}" -f $Name, $dateStr)
        } elseif ($Type -eq 1) {
            $dateStr = if ($RawDate -ne [DateTime]::MinValue) { $RawDate.ToString("yyyy-MM-dd HH:mm") } else { "---" }
            $DisplayString = ("[FILE] {0,-30} | {1}" -f $Name, $dateStr)
        } else {
            $DisplayString = $Name
        }
    }

    return [PSCustomObject]@{
        Type = $Type
        Name = $Name
        RawDate = $RawDate
        DisplayString = $DisplayString
    }
}

function Invoke-CliProcessNonBlocking([string]$ExePath, [string]$CmdArgs, [int]$TimeoutSeconds = 45) {
    if ([string]::IsNullOrWhiteSpace($ExePath)) {
        return [PSCustomObject]@{ ExitCode = -1; Output = ""; StdOut = ""; StdErr = ""; Command = "" }
    }

    $pInfo = New-Object System.Diagnostics.ProcessStartInfo
    if ($ExePath -match '\.(cmd|bat)$') {
        $pInfo.FileName = "cmd.exe"
        $pInfo.Arguments = "/c `"`"$ExePath`" $CmdArgs`""
    } else {
        $pInfo.FileName = $ExePath
        $pInfo.Arguments = $CmdArgs
    }
    $pInfo.UseShellExecute = $false
    $pInfo.CreateNoWindow = $true
    $pInfo.RedirectStandardOutput = $true
    $pInfo.RedirectStandardError = $true
    $pInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $pInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    try {
        $proc = [System.Diagnostics.Process]::Start($pInfo)
    } catch {
        return [PSCustomObject]@{ ExitCode = -1; Output = $_.Exception.Message; StdOut = ""; StdErr = $_.Exception.Message; Command = "$ExePath $CmdArgs" }
    }

    $stdOutTask = $proc.StandardOutput.ReadToEndAsync()
    $stdErrTask = $proc.StandardError.ReadToEndAsync()

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $proc.HasExited -and $sw.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 35
    }

    if (-not $proc.HasExited) {
        try { $proc.Kill() } catch {}
        $exitCode = -1
    } else {
        $proc.WaitForExit()
        $exitCode = $proc.ExitCode
    }

    $stdOut = try { $stdOutTask.GetAwaiter().GetResult() } catch { "" }
    $stdErr = try { $stdErrTask.GetAwaiter().GetResult() } catch { "" }
    $combined = if ([string]::IsNullOrWhiteSpace($stdErr)) { $stdOut } elseif ([string]::IsNullOrWhiteSpace($stdOut)) { $stdErr } else { "$stdOut`n$stdErr" }

    return [PSCustomObject]@{
        ExitCode = $exitCode
        Output = if ($combined) { $combined } else { "" }
        StdOut = if ($stdOut) { $stdOut } else { "" }
        StdErr = if ($stdErr) { $stdErr } else { "" }
        Command = "$ExePath $CmdArgs"
    }
}

# REFACTORED CLI EXECUTION: Uses non-blocking process wrapper with WinForms event pumping and robust JSON extraction
function Execute-Cli-Json($cmdArgs, [bool]$isRclone = $false) {
    $exePath = if ($isRclone) { $Global:RcloneExe } else { if ($Global:GCloudBin) { Join-Path $Global:GCloudBin "gcloud.cmd" } else { "gcloud.cmd" } }
    
    $res = Invoke-CliProcessNonBlocking -ExePath $exePath -CmdArgs $cmdArgs -TimeoutSeconds 45
    if ($res.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($res.StdOut)) {
        $outData = $res.StdOut.Trim()
        $firstChar = $outData.IndexOfAny([char[]]('[', '{'))
        $lastChar = $outData.LastIndexOfAny([char[]](']', '}'))
        
        if ($firstChar -ge 0 -and $lastChar -ge $firstChar) {
            $jsonString = $outData.Substring($firstChar, $lastChar - $firstChar + 1)
            try { return (ConvertFrom-Json -InputObject $jsonString) } catch { return $null }
        }
    }
    return $null
}

function Execute-Cli-Text($cmdArgs, [bool]$isRclone = $false) {
    $exePath = if ($isRclone) { $Global:RcloneExe } else { if ($Global:GCloudBin) { Join-Path $Global:GCloudBin "gcloud.cmd" } else { "gcloud.cmd" } }
    $res = Invoke-CliProcessNonBlocking -ExePath $exePath -CmdArgs $cmdArgs -TimeoutSeconds 45
    if ($res.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($res.StdOut)) {
        return $res.StdOut
    }
    return ""
}

function Test-ValidGcsBucketName([string]$name) {
    if ([string]::IsNullOrWhiteSpace($name)) { return $false }
    $n = $name.Trim() -replace '^gs://', '' -replace '/$', ''
    if ($n.Length -lt 3 -or $n.Length -gt 222) { return $false }
    return ($n -cmatch '^[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]$')
}

function Execute-Gsutil-Result($cmdArgs) {
    $gsutilCmd = $null
    try { $gsutilCmd = Get-Command "gsutil.cmd" -ErrorAction Stop } catch {}
    if (-not $gsutilCmd) {
        try { $gsutilCmd = Get-Command "gsutil" -ErrorAction Stop } catch {}
    }

    if (-not $gsutilCmd) {
        return [PSCustomObject]@{ ExitCode = -1; Output = "gsutil not found"; Command = "gsutil $cmdArgs" }
    }

    return (Invoke-CliProcessNonBlocking -ExePath $gsutilCmd.Source -CmdArgs $cmdArgs -TimeoutSeconds 45)
}

# Returns a status label that reflects which OAuth credentials are active in the rclone config.
# Reads the persisted rclone config after auth so the answer is always definitive.
function Get-DriveAuthLabel {
    try {
        if (Test-Path -LiteralPath $Global:TempConfig) {
            $cfg = Get-Content -LiteralPath $Global:TempConfig -Raw
            # Find the [GWorkspaceAuth] section and check for a non-empty client_id line
            if ($cfg -match "(?ms)\[$([regex]::Escape($Global:RemoteName))\].*?client_id\s*=\s*([^\r\n]+)") {
                $storedId = $Matches[1].Trim()
                if (-not [string]::IsNullOrWhiteSpace($storedId)) {
                    return "Auth (GDrive - Custom ID)"
                }
            }
        }
    } catch {}
    return "Auth (GDrive - Built-in)"
}

function Execute-Cli-Result($cmdArgs, [bool]$isRclone = $false) {
    $exePath = if ($isRclone) { $Global:RcloneExe } else { if ($Global:GCloudBin) { Join-Path $Global:GCloudBin "gcloud.cmd" } else { "gcloud.cmd" } }
    return (Invoke-CliProcessNonBlocking -ExePath $exePath -CmdArgs $cmdArgs -TimeoutSeconds 45)
}

function Test-TransferAuthValid([string]$Provider) {
    if ($Provider -eq "LOCAL" -or [string]::IsNullOrWhiteSpace($Provider)) { return $true }
    if ($Provider -eq "GCS") {
        if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount") {
            return (-not [string]::IsNullOrWhiteSpace($Global:AppSettings.GcsServiceAccountKeyPath) -and (Test-Path -LiteralPath $Global:AppSettings.GcsServiceAccountKeyPath))
        }
        if ($Global:AppSettings.ForceRcloneGcs) {
            return (Test-RcloneRemoteHasToken $Global:GcsBridgeName)
        }
        $tokRes = Execute-Cli-Result -cmdArgs "auth print-access-token" -isRclone $false
        if ($tokRes.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($tokRes.StdOut) -or $tokRes.Output -match "(?i)Reauthentication is needed|invalid_grant|expired|ERROR:") {
            return $false
        }
        return $true
    }
    if ($Provider -eq "GDRIVE") {
        if (-not (Test-RcloneRemoteHasToken $Global:RemoteName)) { return $false }
        $aboutRes = Execute-Cli-Result -cmdArgs "about `"${Global:RemoteName}:`" --config `"$Global:TempConfig`" --contimeout 15s --timeout 20s" -isRclone $true
        if ($aboutRes.ExitCode -ne 0 -and $aboutRes.Output -match "(?i)invalid_grant|token expired|reauth|401 Unauthorized|couldn't fetch token") {
            return $false
        }
        return $true
    }
    return $true
}

function Get-GcsProjectArg([object]$ProjectValue) {
    if (-not [string]::IsNullOrWhiteSpace($ProjectValue) -and $ProjectValue -notmatch "No Project" -and $ProjectValue -notmatch "^---") {
        return "--project=`"$ProjectValue`""
    }
    return ""
}

function Get-SourceLeafName {
    if (-not $Global:SrcIsFile) { return "" }
    if ($Global:SrcProvider -eq "LOCAL") {
        return (Split-Path $Global:SrcLocalPath -Leaf)
    }
    if ([string]::IsNullOrWhiteSpace($Global:SrcPath)) { return "" }
    return (($Global:SrcPath.TrimEnd('/') -split '/')[-1])
}

function Is-Filtered([string]$name) {
    $sysRegex = '(?i)^(desktop\.ini|thumbs\.db|\$RECYCLE\.BIN|System Volume Information|pagefile\.sys|hiberfil\.sys|swapfile\.sys|\$SysReset|\$Windows\.~BT|\$Windows\.~WS|\$WinREAgent)$'
    if ($name -match $sysRegex) { return $true }
    
    if ($Global:CustomFilters -and $Global:CustomFilters.Count -gt 0) {
        foreach ($cf in $Global:CustomFilters) {
            if ([string]::IsNullOrWhiteSpace($cf)) { continue }
            $leafFilter = ($cf -split '[\\/]' | Where-Object { $_ -ne "" })[-1]
            if ($leafFilter) {
                $rx = '^' + ([regex]::Escape($leafFilter) -replace '\\\*', '.*' -replace '\\\?', '.') + '$'
                if ($name -match "(?i)$rx") { return $true }
            }
        }
    }
    return $false
}

function Show-FilterDialog {
    $FF = New-Object System.Windows.Forms.Form
    $FF.Text = "Exclusion Filters"
    $FF.Size = New-Object System.Drawing.Size(350, 450)
    $FF.StartPosition = "CenterParent"
    $FF.FormBorderStyle = "FixedDialog"
    $FF.MaximizeBox = $false; $FF.MinimizeBox = $false
    $FF.BackColor = $Form.BackColor; $FF.ForeColor = $Form.ForeColor

    $lblF = New-Object System.Windows.Forms.Label
    $FF.Text = "Global Exclusion Filters (Applied to All Profiles)"
    $lblF.Text = "Global Exclusion Filters (applied to all profiles):"
    $lblF.Location = New-Object System.Drawing.Point(10, 10)
    $lblF.Font = $BoldFont
    $lblF.AutoSize = $true
    $FF.Controls.Add($lblF)

    $lbxF = New-Object System.Windows.Forms.ListBox
    $lbxF.Location = New-Object System.Drawing.Point(10, 35)
    $lbxF.Size = New-Object System.Drawing.Size(310, 300)
    $lbxF.BackColor = $InputColor; $lbxF.ForeColor = $TextColor
    $lbxF.BorderStyle = "FixedSingle"
    $gFiltersSrc = if ($Global:AppSettings.CustomFilters -and $Global:AppSettings.CustomFilters.Count -gt 0) { $Global:AppSettings.CustomFilters } else { $Global:DefaultFilters }
    foreach ($f in $gFiltersSrc) { [void]$lbxF.Items.Add($f) }
    $FF.Controls.Add($lbxF)

    $btnAdd = New-Object System.Windows.Forms.Button
    $btnAdd.Text = "+ Add"
    $btnAdd.Location = New-Object System.Drawing.Point(10, 345)
    $btnAdd.Size = New-Object System.Drawing.Size(80, 25)
    Set-FlatButton $btnAdd
    $FF.Controls.Add($btnAdd)

    $btnRem = New-Object System.Windows.Forms.Button
    $btnRem.Text = "- Remove"
    $btnRem.Location = New-Object System.Drawing.Point(100, 345)
    $btnRem.Size = New-Object System.Drawing.Size(80, 25)
    Set-FlatButton $btnRem
    $FF.Controls.Add($btnRem)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = "OK"
    $btnOk.Location = New-Object System.Drawing.Point(150, 380)
    $btnOk.Size = New-Object System.Drawing.Size(80, 30)
    Set-FlatButton $btnOk
    $FF.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = "Cancel"
    $btnCancel.Location = New-Object System.Drawing.Point(240, 380)
    $btnCancel.Size = New-Object System.Drawing.Size(80, 30)
    Set-FlatButton $btnCancel
    $FF.Controls.Add($btnCancel)

    $btnAdd.Add_Click({
        $newF = [Microsoft.VisualBasic.Interaction]::InputBox("Enter exclusion pattern (e.g. *.tmp, \System Volume Information\):", "Add Filter", "")
        if (![string]::IsNullOrWhiteSpace($newF)) { [void]$lbxF.Items.Add($newF.Trim()) }
    })
    
    $lbxF.Add_DoubleClick({
        if ($lbxF.SelectedIndex -ge 0) {
            $current = $lbxF.SelectedItem
            $edited = [Microsoft.VisualBasic.Interaction]::InputBox("Edit exclusion pattern:", "Edit Filter", $current)
            if (![string]::IsNullOrWhiteSpace($edited)) {
                $lbxF.Items[$lbxF.SelectedIndex] = $edited.Trim()
            }
        }
    })

    $btnRem.Add_Click({
        if ($lbxF.SelectedIndex -ge 0) { $lbxF.Items.RemoveAt($lbxF.SelectedIndex) }
    })

    $btnOk.Add_Click({
        $Global:CustomFilters = @()
        foreach ($item in $lbxF.Items) { $Global:CustomFilters += $item }
        
        $Global:AppSettings.CustomFilters = $Global:CustomFilters
        Save-Settings
        
        $FF.DialogResult = "OK"
        $FF.Close()
        
        if ($Global:SrcProvider -ne "" -and $Global:SrcPath -ne $null) { Update-Directory $true }
    })

    $btnCancel.Add_Click({ $FF.DialogResult = "Cancel"; $FF.Close() })

    $FF.ShowDialog() | Out-Null
}

$BtnSrcFilter.Add_Click({ Show-FilterDialog })

function Show-SettingsDialog {
    $SF = New-Object System.Windows.Forms.Form
    $SF.Text = "Configuration Settings"
    $SF.Size = New-Object System.Drawing.Size(530, 785); $SF.StartPosition = "CenterParent"; $SF.FormBorderStyle = "FixedDialog"; $SF.MaximizeBox = $false; $SF.MinimizeBox = $false
    $SF.BackColor = $Form.BackColor; $SF.ForeColor = $Form.ForeColor
    
    $lblR = New-Object System.Windows.Forms.Label; $lblR.Text = "Rclone.exe Path:"; $lblR.Location = New-Object System.Drawing.Point(15, 20); $lblR.AutoSize = $true; $SF.Controls.Add($lblR)
    $txtR = New-Object System.Windows.Forms.TextBox; $txtR.Location = New-Object System.Drawing.Point(120, 17); $txtR.Size = New-Object System.Drawing.Size(290, 20); $txtR.Text = $Global:AppSettings.RclonePath; $txtR.BackColor = $TxtTaskName.BackColor; $txtR.ForeColor = $TxtTaskName.ForeColor; $txtR.BorderStyle = "FixedSingle"; $SF.Controls.Add($txtR)
    $btnBR = New-Object System.Windows.Forms.Button; $btnBR.Text = "Browse"; $btnBR.Location = New-Object System.Drawing.Point(420, 15); $btnBR.FlatStyle="Flat"; $btnBR.FlatAppearance.BorderSize=1; $btnBR.FlatAppearance.BorderColor=[System.Drawing.Color]::Gray; $btnBR.BackColor = $BtnSettings.BackColor; $btnBR.ForeColor = $BtnSettings.ForeColor; $SF.Controls.Add($btnBR)
    
    $lblG = New-Object System.Windows.Forms.Label; $lblG.Text = "GCloud Bin Dir:"; $lblG.Location = New-Object System.Drawing.Point(15, 55); $lblG.AutoSize = $true; $SF.Controls.Add($lblG)
    $txtG = New-Object System.Windows.Forms.TextBox; $txtG.Location = New-Object System.Drawing.Point(120, 52); $txtG.Size = New-Object System.Drawing.Size(290, 20); $txtG.Text = $Global:AppSettings.GCloudPath; $txtG.BackColor = $TxtTaskName.BackColor; $txtG.ForeColor = $TxtTaskName.ForeColor; $txtG.BorderStyle = "FixedSingle"; $SF.Controls.Add($txtG)
    $btnBG = New-Object System.Windows.Forms.Button; $btnBG.Text = "Browse"; $btnBG.Location = New-Object System.Drawing.Point(420, 50); $btnBG.FlatStyle="Flat"; $btnBG.FlatAppearance.BorderSize=1; $btnBG.FlatAppearance.BorderColor=[System.Drawing.Color]::Gray; $btnBG.BackColor = $BtnSettings.BackColor; $btnBG.ForeColor = $BtnSettings.ForeColor; $SF.Controls.Add($btnBG)
    
    $lblNote = New-Object System.Windows.Forms.Label; $lblNote.Text = "Note: These paths are optional. If you have already added Google Cloud SDK and Rclone to your System Environment Variables (PATH), you can leave these blank."; $lblNote.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Italic); $lblNote.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightGray } else { [System.Drawing.Color]::DimGray }; $lblNote.Location = New-Object System.Drawing.Point(15, 85); $lblNote.Size = New-Object System.Drawing.Size(485, 40); $SF.Controls.Add($lblNote)

    $chkDebug = New-Object System.Windows.Forms.CheckBox
    $chkDebug.Text = "Enable Verbose Debug Logging (Requires extra pre-scan time)"
    $chkDebug.Location = New-Object System.Drawing.Point(15, 130)
    $chkDebug.Size = New-Object System.Drawing.Size(485, 20)
    $chkDebug.Checked = $Global:AppSettings.IsDebugMode
    $SF.Controls.Add($chkDebug)
    
    $chkForceRclone = New-Object System.Windows.Forms.CheckBox
    $chkForceRclone.Text = "Force Rclone engine for Local <-> GCS transfers (Bypasses gcloud session limits)"
    $chkForceRclone.Location = New-Object System.Drawing.Point(15, 155)
    $chkForceRclone.Size = New-Object System.Drawing.Size(485, 20)
    $chkForceRclone.Checked = $Global:AppSettings.ForceRcloneGcs
    $SF.Controls.Add($chkForceRclone)

    $lblT = New-Object System.Windows.Forms.Label; $lblT.Text = "Transfer Threads (1-16):"; $lblT.Location = New-Object System.Drawing.Point(15, 185); $lblT.AutoSize = $true; $SF.Controls.Add($lblT)
    
    $cmbT = New-Object System.Windows.Forms.ComboBox; $cmbT.Location = New-Object System.Drawing.Point(200, 182); $cmbT.Size = New-Object System.Drawing.Size(55, 20); $cmbT.DropDownStyle = "DropDownList"; $cmbT.FlatStyle = "Flat"; [void]$cmbT.Items.AddRange(@(1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16)); $selT = [math]::Min(16, [math]::Max(1, [int]$Global:AppSettings.TransferThreads)); $cmbT.SelectedItem = $selT; $cmbT.BackColor = $TxtTaskName.BackColor; $cmbT.ForeColor = $TxtTaskName.ForeColor; $SF.Controls.Add($cmbT)

    $lblTWarn = New-Object System.Windows.Forms.Label; $lblTWarn.UseMnemonic = $false; $lblTWarn.Text = "GCS & Local use full parallelism (8-16 recommended for GCS/SSD). Google Drive jobs auto-cap at 4 threads with TPS throttling to prevent 403 quota errors."; $lblTWarn.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Italic); $lblTWarn.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightCoral } else { [System.Drawing.Color]::IndianRed }; $lblTWarn.Location = New-Object System.Drawing.Point(15, 210); $lblTWarn.Size = New-Object System.Drawing.Size(485, 32); $SF.Controls.Add($lblTWarn)

    # --- Google Cloud Storage Service Account section ---
    $lblSASection = New-Object System.Windows.Forms.Label; $lblSASection.Text = "Google Cloud Storage - Service Account (Optional):"; $lblSASection.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold); $lblSASection.Location = New-Object System.Drawing.Point(15, 248); $lblSASection.AutoSize = $true; $SF.Controls.Add($lblSASection)

    $lblSANote = New-Object System.Windows.Forms.Label
    $lblSANote.UseMnemonic = $false
    $lblSANote.Text = "Optional. Select a Service Account JSON key file to authenticate headless GCS transfers instead of interactive User OAuth."
    $lblSANote.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Italic)
    $lblSANote.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightGray } else { [System.Drawing.Color]::DimGray }
    $lblSANote.Location = New-Object System.Drawing.Point(15, 268); $lblSANote.Size = New-Object System.Drawing.Size(485, 32); $SF.Controls.Add($lblSANote)

    $lblSAKey = New-Object System.Windows.Forms.Label; $lblSAKey.Text = "JSON Key Path:"; $lblSAKey.Location = New-Object System.Drawing.Point(15, 306); $lblSAKey.AutoSize = $true; $SF.Controls.Add($lblSAKey)
    $txtSAKey = New-Object System.Windows.Forms.TextBox; $txtSAKey.Location = New-Object System.Drawing.Point(120, 303); $txtSAKey.Size = New-Object System.Drawing.Size(240, 20); $txtSAKey.Text = $Global:AppSettings.GcsServiceAccountKeyPath; $txtSAKey.BackColor = $TxtTaskName.BackColor; $txtSAKey.ForeColor = $TxtTaskName.ForeColor; $txtSAKey.BorderStyle = "FixedSingle"; $SF.Controls.Add($txtSAKey)
    $btnBrowseSA = New-Object System.Windows.Forms.Button; $btnBrowseSA.Text = "Browse"; $btnBrowseSA.Location = New-Object System.Drawing.Point(365, 301); $btnBrowseSA.Size = New-Object System.Drawing.Size(65, 24); $btnBrowseSA.FlatStyle="Flat"; $btnBrowseSA.FlatAppearance.BorderSize=1; $btnBrowseSA.FlatAppearance.BorderColor=[System.Drawing.Color]::Gray; $btnBrowseSA.BackColor = $BtnSettings.BackColor; $btnBrowseSA.ForeColor = $BtnSettings.ForeColor; $SF.Controls.Add($btnBrowseSA)
    $btnClearSA = New-Object System.Windows.Forms.Button; $btnClearSA.Text = "Clear"; $btnClearSA.Location = New-Object System.Drawing.Point(435, 301); $btnClearSA.Size = New-Object System.Drawing.Size(55, 24); $btnClearSA.FlatStyle="Flat"; $btnClearSA.FlatAppearance.BorderSize=1; $btnClearSA.FlatAppearance.BorderColor=[System.Drawing.Color]::Gray; $btnClearSA.BackColor = $BtnSettings.BackColor; $btnClearSA.ForeColor = $BtnSettings.ForeColor; $SF.Controls.Add($btnClearSA)

    # --- Google Drive API credentials section ---
    $lblDivider = New-Object System.Windows.Forms.Label; $lblDivider.Text = "Google Drive API - Custom OAuth Client (Optional):"; $lblDivider.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold); $lblDivider.Location = New-Object System.Drawing.Point(15, 338); $lblDivider.AutoSize = $true; $SF.Controls.Add($lblDivider)

    $lblDriveNote = New-Object System.Windows.Forms.Label
    $lblDriveNote.UseMnemonic = $false
    $lblDriveNote.Text = "Optional. Leave blank to use rclone's shared built-in credentials. To use a custom Client ID: enter values, click Save & Apply, then click Login/Auth to re-authenticate."
    $lblDriveNote.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Italic)
    $lblDriveNote.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightGray } else { [System.Drawing.Color]::DimGray }
    $lblDriveNote.Location = New-Object System.Drawing.Point(15, 358); $lblDriveNote.Size = New-Object System.Drawing.Size(485, 32); $SF.Controls.Add($lblDriveNote)

    $lblCId = New-Object System.Windows.Forms.Label; $lblCId.Text = "Client ID:"; $lblCId.Location = New-Object System.Drawing.Point(15, 396); $lblCId.AutoSize = $true; $SF.Controls.Add($lblCId)
    $txtCId = New-Object System.Windows.Forms.TextBox; $txtCId.Location = New-Object System.Drawing.Point(120, 393); $txtCId.Size = New-Object System.Drawing.Size(370, 20); $txtCId.Text = $Global:AppSettings.DriveClientId; $txtCId.BackColor = $TxtTaskName.BackColor; $txtCId.ForeColor = $TxtTaskName.ForeColor; $txtCId.BorderStyle = "FixedSingle"; $SF.Controls.Add($txtCId)

    $lblCSec = New-Object System.Windows.Forms.Label; $lblCSec.Text = "Client Secret:"; $lblCSec.Location = New-Object System.Drawing.Point(15, 424); $lblCSec.AutoSize = $true; $SF.Controls.Add($lblCSec)
    $txtCSec = New-Object System.Windows.Forms.TextBox; $txtCSec.Location = New-Object System.Drawing.Point(120, 421); $txtCSec.Size = New-Object System.Drawing.Size(370, 20); $txtCSec.Text = $Global:AppSettings.DriveClientSecret; $txtCSec.BackColor = $TxtTaskName.BackColor; $txtCSec.ForeColor = $TxtTaskName.ForeColor; $txtCSec.BorderStyle = "FixedSingle"; $txtCSec.UseSystemPasswordChar = $true; $SF.Controls.Add($txtCSec)

    $chkShowSec = New-Object System.Windows.Forms.CheckBox; $chkShowSec.Text = "Show Secret"; $chkShowSec.Location = New-Object System.Drawing.Point(120, 446); $chkShowSec.AutoSize = $true; $chkShowSec.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightGray } else { [System.Drawing.Color]::DimGray }; $SF.Controls.Add($chkShowSec)
    $chkShowSec.Add_CheckedChanged({ $txtCSec.UseSystemPasswordChar = -not $chkShowSec.Checked })

    $chkAutoResume = New-Object System.Windows.Forms.CheckBox
    $chkAutoResume.Text = "Auto-Resume on Network Drop / 403 Quota Cooldown (120s backoff)"
    $chkAutoResume.Location = New-Object System.Drawing.Point(15, 474)
    $chkAutoResume.Size = New-Object System.Drawing.Size(370, 20)
    $chkAutoResume.Checked = [bool]$Global:AppSettings.AutoResumeOnQuotaOrNet
    $SF.Controls.Add($chkAutoResume)

    $lblMaxRetry = New-Object System.Windows.Forms.Label; $lblMaxRetry.Text = "Max:"; $lblMaxRetry.Location = New-Object System.Drawing.Point(390, 476); $lblMaxRetry.AutoSize = $true; $SF.Controls.Add($lblMaxRetry)
    $cmbMaxRetry = New-Object System.Windows.Forms.ComboBox; $cmbMaxRetry.Location = New-Object System.Drawing.Point(425, 473); $cmbMaxRetry.Size = New-Object System.Drawing.Size(50, 20); $cmbMaxRetry.DropDownStyle = "DropDownList"; $cmbMaxRetry.FlatStyle = "Flat"; [void]$cmbMaxRetry.Items.AddRange(@(1,2,3,5)); $cmbMaxRetry.SelectedItem = if ($Global:AppSettings.AutoResumeMaxAttempts) { [int]$Global:AppSettings.AutoResumeMaxAttempts } else { 3 }; $cmbMaxRetry.BackColor = $TxtTaskName.BackColor; $cmbMaxRetry.ForeColor = $TxtTaskName.ForeColor; $SF.Controls.Add($cmbMaxRetry)

    $chkMinTray = New-Object System.Windows.Forms.CheckBox
    $chkMinTray.Text = "Minimize to Windows System Tray with completion notifications"
    $chkMinTray.Location = New-Object System.Drawing.Point(15, 502)
    $chkMinTray.Size = New-Object System.Drawing.Size(470, 20)
    $chkMinTray.Checked = [bool]$Global:AppSettings.MinimizeToTray
    $SF.Controls.Add($chkMinTray)

    $chkDisableHttp2 = New-Object System.Windows.Forms.CheckBox
    $chkDisableHttp2.Text = "Disable HTTP/2 for Rclone (--disable-http2; use HTTP/1.1)"
    $chkDisableHttp2.Location = New-Object System.Drawing.Point(15, 530)
    $chkDisableHttp2.Size = New-Object System.Drawing.Size(470, 20)
    $chkDisableHttp2.Checked = [bool]$Global:AppSettings.DisableHttp2
    $SF.Controls.Add($chkDisableHttp2)

    $lblHttp2Note = New-Object System.Windows.Forms.Label
    $lblHttp2Note.UseMnemonic = $false
    $lblHttp2Note.Text = "Optional. Uses separate TLS 1.2/1.3 (HTTP/1.1) connections per thread instead of 1 shared HTTP/2 connection. Can improve GCS bulk upload speeds over VPN/WAN; keep unchecked for tiny-file jobs."
    $lblHttp2Note.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Italic)
    $lblHttp2Note.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightGray } else { [System.Drawing.Color]::DimGray }
    $lblHttp2Note.Location = New-Object System.Drawing.Point(33, 550); $lblHttp2Note.Size = New-Object System.Drawing.Size(467, 44)
    $SF.Controls.Add($lblHttp2Note)

    $chkLogSkipped = New-Object System.Windows.Forms.CheckBox
    $chkLogSkipped.Text = "Log Individual Skipped/Unchanged Files (Verbose)"
    $chkLogSkipped.Location = New-Object System.Drawing.Point(15, 598)
    $chkLogSkipped.Size = New-Object System.Drawing.Size(470, 20)
    $chkLogSkipped.Checked = [bool]$Global:AppSettings.LogSkippedFiles
    $SF.Controls.Add($chkLogSkipped)

    $lblLogSkippedNote = New-Object System.Windows.Forms.Label
    $lblLogSkippedNote.UseMnemonic = $false
    $lblLogSkippedNote.Text = "Optional (default: off). Records each unchanged/matched file in Live Details, CSV, and HTML reports using filtered Rclone DEBUG output. Keep unchecked for fastest performance on 100k+ file transfers (aggregate Skipped/Unchanged count is always shown)."
    $lblLogSkippedNote.Font = New-Object System.Drawing.Font("Segoe UI", 8, [System.Drawing.FontStyle]::Italic)
    $lblLogSkippedNote.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightGray } else { [System.Drawing.Color]::DimGray }
    $lblLogSkippedNote.Location = New-Object System.Drawing.Point(33, 618); $lblLogSkippedNote.Size = New-Object System.Drawing.Size(467, 42)
    $SF.Controls.Add($lblLogSkippedNote)

    $btnGlobalFilters = New-Object System.Windows.Forms.Button; $btnGlobalFilters.Text = "Global Exclusion Filters..."; $btnGlobalFilters.Location = New-Object System.Drawing.Point(15, 666); $btnGlobalFilters.Size = New-Object System.Drawing.Size(175, 28); $btnGlobalFilters.FlatStyle="Flat"; $btnGlobalFilters.FlatAppearance.BorderSize=1; $btnGlobalFilters.FlatAppearance.BorderColor=[System.Drawing.Color]::Gray; $btnGlobalFilters.BackColor = $BtnSettings.BackColor; $btnGlobalFilters.ForeColor = $BtnSettings.ForeColor; $SF.Controls.Add($btnGlobalFilters)
    $btnGlobalFilters.Add_Click({ Show-FilterDialog })

    $btnSave = New-Object System.Windows.Forms.Button; $btnSave.Text = "Save & Apply"; $btnSave.Location = New-Object System.Drawing.Point(120, 704); $btnSave.Size = New-Object System.Drawing.Size(120, 30); $btnSave.FlatStyle="Flat"; $btnSave.FlatAppearance.BorderSize=1; $btnSave.FlatAppearance.BorderColor=[System.Drawing.Color]::Gray; $btnSave.BackColor = $BtnSettings.BackColor; $btnSave.ForeColor = $BtnSettings.ForeColor; $SF.Controls.Add($btnSave)
    
    $btnHelp = New-Object System.Windows.Forms.Button; $btnHelp.Text = "Help / Guide"; $btnHelp.Location = New-Object System.Drawing.Point(260, 704); $btnHelp.Size = New-Object System.Drawing.Size(120, 30); $btnHelp.FlatStyle="Flat"; $btnHelp.FlatAppearance.BorderSize=1; $btnHelp.FlatAppearance.BorderColor=[System.Drawing.Color]::Gray; $btnHelp.BackColor = $BtnSettings.BackColor; $btnHelp.ForeColor = $BtnSettings.ForeColor; $SF.Controls.Add($btnHelp)
    
    $btnBR.Add_Click({ $fd = New-Object System.Windows.Forms.OpenFileDialog; $fd.Filter = "Executable (*.exe)|*.exe"; if ($fd.ShowDialog() -eq "OK") { $txtR.Text = $fd.FileName } })
    $btnBG.Add_Click({ $fb = New-Object System.Windows.Forms.FolderBrowserDialog; if ($fb.ShowDialog() -eq "OK") { $txtG.Text = $fb.SelectedPath } })
    $btnBrowseSA.Add_Click({ 
        $ofd = New-Object System.Windows.Forms.OpenFileDialog
        $ofd.Filter = "JSON Key Files (*.json)|*.json|All Files (*.*)|*.*"
        $ofd.Title = "Select Google Cloud Service Account JSON Key"
        if ($ofd.ShowDialog() -eq "OK") {
            $info = Get-GcsServiceAccountInfo $ofd.FileName
            if ($info) {
                $txtSAKey.Text = $ofd.FileName
            } else {
                [System.Windows.Forms.MessageBox]::Show("The selected file is not a valid Google Cloud Service Account JSON key.", "Invalid Key File", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            }
        }
    })
    $btnHelp.Add_Click({ 
        $guideUrl = "https://github.com/tonyyang-noaa/nwc-data-transfer-tool-repo/blob/main/USER_GUIDE.md"
        $localGuide = if (-not [string]::IsNullOrEmpty($Global:ScriptDir)) { Join-Path -Path $Global:ScriptDir -ChildPath "USER_GUIDE.md" } else { "USER_GUIDE.md" }
        try {
            Start-Process $guideUrl
        } catch {
            if ($localGuide -and (Test-Path -LiteralPath $localGuide -ErrorAction SilentlyContinue)) {
                Start-Process $localGuide
            }
        }
    })
    $btnSave.Add_Click({ 
        $Global:AppSettings.RclonePath = $txtR.Text
        $Global:AppSettings.GCloudPath = $txtG.Text
        $Global:AppSettings.IsDebugMode = $chkDebug.Checked
        $Global:AppSettings.TransferThreads = $cmbT.SelectedItem
        $Global:AppSettings.DriveClientId = $txtCId.Text.Trim()
        $Global:AppSettings.DriveClientSecret = $txtCSec.Text.Trim()
        $Global:AppSettings.ForceRcloneGcs = $chkForceRclone.Checked
        $Global:AppSettings.AutoResumeOnQuotaOrNet = $chkAutoResume.Checked
        $Global:AppSettings.AutoResumeMaxAttempts = [int]$cmbMaxRetry.SelectedItem
        $Global:AppSettings.MinimizeToTray = $chkMinTray.Checked
        $Global:AppSettings.DisableHttp2 = $chkDisableHttp2.Checked
        $Global:AppSettings.LogSkippedFiles = $chkLogSkipped.Checked
        
        $newSaKey = $txtSAKey.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($newSaKey)) {
            if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount") {
                Revoke-GcsServiceAccount
            }
            $Global:AppSettings.GcsServiceAccountKeyPath = ""
        } else {
            if (Test-Path -LiteralPath $newSaKey) {
                $Global:AppSettings.GcsServiceAccountKeyPath = $newSaKey
                Activate-GcsServiceAccount $newSaKey | Out-Null
            }
        }
        
        Save-Settings; Set-RcloneEnvironment; Set-GCloudEnvironment
        [System.Windows.Forms.MessageBox]::Show("Settings saved.", "Settings Saved") | Out-Null; $SF.Close() 
    })
    $SF.ShowDialog() | Out-Null
}

# REFACTORED: Now correctly accepts $IsSrc to map the exact Project ID needed to authenticate restricted buckets
function Get-GcsBearerTokenCached([string]$ProbeBucket = "") {
    $modeKey = if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount") {
        "SA"
    } elseif ($Global:AppSettings.ForceRcloneGcs) {
        "RcloneOAuth"
    } else {
        "GCloudSDK"
    }
    if ($modeKey -eq "SA") { return $null }

    $nowUtc = [DateTimeOffset]::UtcNow
    if ($Global:GcsTokenCache.ContainsKey($modeKey)) {
        $entry = $Global:GcsTokenCache[$modeKey]
        if ($entry -and -not [string]::IsNullOrWhiteSpace($entry.Token) -and $entry.ExpiresUtc -gt $nowUtc.AddMinutes(2)) {
            return [string]$entry.Token
        }
    }

    if ($modeKey -eq "RcloneOAuth") {
        try {
            if ($Global:TempConfig -and [System.IO.File]::Exists($Global:TempConfig)) {
                $cfgTxt = [System.IO.File]::ReadAllText($Global:TempConfig)
                $mSec = [regex]::Match($cfgTxt, "(?ms)\[$([regex]::Escape($Global:GcsBridgeName))\](.*?)(?=^\[|\z)")
                if ($mSec.Success) {
                    $mTok = [regex]::Match($mSec.Groups[1].Value, '(?m)^\s*token\s*=\s*(\{.*\})\s*$')
                    if ($mTok.Success) {
                        $tObj = $mTok.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop
                        $expUtc = $nowUtc.AddMinutes(30)
                        $needsRefresh = $false
                        if ($tObj.expiry) {
                            try {
                                $expUtc = [DateTimeOffset]::Parse([string]$tObj.expiry)
                                if ($expUtc -lt $nowUtc.AddMinutes(2)) { $needsRefresh = $true }
                            } catch {}
                        }
                        if ($needsRefresh -and $Global:RcloneExe) {
                            $probeTarget = if (-not [string]::IsNullOrWhiteSpace($ProbeBucket)) { "${Global:GcsBridgeName}:${ProbeBucket}" } else { "${Global:GcsBridgeName}:" }
                            [void](Execute-Cli-Result -cmdArgs "lsd `"$probeTarget`" --max-depth 1 --contimeout 10s --timeout 15s --config `"$Global:TempConfig`"" -isRclone $true)
                            $cfgTxt = [System.IO.File]::ReadAllText($Global:TempConfig)
                            $mSec2 = [regex]::Match($cfgTxt, "(?ms)\[$([regex]::Escape($Global:GcsBridgeName))\](.*?)(?=^\[|\z)")
                            if ($mSec2.Success) {
                                $mTok2 = [regex]::Match($mSec2.Groups[1].Value, '(?m)^\s*token\s*=\s*(\{.*\})\s*$')
                                if ($mTok2.Success) {
                                    $tObj = $mTok2.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop
                                    if ($tObj.expiry) { try { $expUtc = [DateTimeOffset]::Parse([string]$tObj.expiry) } catch {} }
                                }
                            }
                        }
                        if ($tObj -and -not [string]::IsNullOrWhiteSpace($tObj.access_token)) {
                            $Global:GcsTokenCache[$modeKey] = [PSCustomObject]@{ Token = [string]$tObj.access_token; ExpiresUtc = $expUtc }
                            return [string]$tObj.access_token
                        }
                    }
                }
            }
        } catch {}
        return $null
    }

    try {
        $tRes = Execute-Cli-Result -cmdArgs "auth print-access-token" -isRclone $false
        if ($tRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($tRes.StdOut)) {
            $tok = ($tRes.StdOut.Trim() -split "`r?`n")[0].Trim()
            if (-not [string]::IsNullOrWhiteSpace($tok)) {
                $Global:GcsTokenCache[$modeKey] = [PSCustomObject]@{ Token = $tok; ExpiresUtc = $nowUtc.AddMinutes(20) }
                return $tok
            }
        }
    } catch {}
    return $null
}

function Get-GcsProjectsFast {
    if ($null -ne $Global:GcsProjectCache -and $Global:GcsProjectCache.Count -gt 0) {
        return $Global:GcsProjectCache
    }
    $list = [System.Collections.Generic.List[string]]::new()
    $tok = Get-GcsBearerTokenCached
    if (-not [string]::IsNullOrWhiteSpace($tok)) {
        try {
            [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
            $headers = @{ Authorization = "Bearer $tok" }
            $pageToken = ""
            do {
                $uri = "https://cloudresourcemanager.googleapis.com/v1/projects?filter=lifecycleState%3AACTIVE&pageSize=500"
                if (-not [string]::IsNullOrWhiteSpace($pageToken)) { $uri += "&pageToken=" + [System.Uri]::EscapeDataString($pageToken) }
                $resp = Invoke-RestMethod -Uri $uri -Headers $headers -Method Get -TimeoutSec 12 -ErrorAction Stop
                if ($resp -and $resp.projects) {
                    foreach ($prj in $resp.projects) {
                        if ($prj.projectId -and -not $list.Contains([string]$prj.projectId)) {
                            $list.Add([string]$prj.projectId)
                        }
                    }
                }
                $pageToken = if ($resp -and $resp.nextPageToken) { [string]$resp.nextPageToken } else { "" }
            } while (-not [string]::IsNullOrWhiteSpace($pageToken))
        } catch {}
    }
    if ($list.Count -eq 0 -and -not $Global:AppSettings.ForceRcloneGcs) {
        try {
            $data = Execute-Cli-Json -cmdArgs "projects list --format=json" -isRclone $false
            if ($data) {
                $dArray = if ($data -is [array]) { $data } else { @($data) }
                foreach ($d in $dArray) {
                    if ($d.projectId -and -not $list.Contains([string]$d.projectId)) { $list.Add([string]$d.projectId) }
                }
            }
        } catch {}
    }
    if ($list.Count -gt 0) {
        $list.Sort()
        $Global:GcsProjectCache = @($list)
    }
    return @($list)
}

function Get-GcsBucketsFast([string]$ProjectId) {
    if ([string]::IsNullOrWhiteSpace($ProjectId)) { return @() }
    if ($Global:GcsBucketCache.ContainsKey($ProjectId)) {
        return @($Global:GcsBucketCache[$ProjectId])
    }
    $discovered = [System.Collections.Generic.List[string]]::new()
    $tok = Get-GcsBearerTokenCached
    if (-not [string]::IsNullOrWhiteSpace($tok)) {
        try {
            [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
            $headers = @{ Authorization = "Bearer $tok" }
            $pageToken = ""
            do {
                $uri = "https://storage.googleapis.com/storage/v1/b?project=" + [System.Uri]::EscapeDataString($ProjectId) + "&projection=noAcl&fields=nextPageToken,items(name)&maxResults=1000"
                if (-not [string]::IsNullOrWhiteSpace($pageToken)) { $uri += "&pageToken=" + [System.Uri]::EscapeDataString($pageToken) }
                $resp = Invoke-RestMethod -Uri $uri -Headers $headers -Method Get -TimeoutSec 12 -ErrorAction Stop
                if ($resp -and $resp.items) {
                    foreach ($b in $resp.items) {
                        $bClean = ([string]$b.name).Trim() -replace '^gs://', '' -replace '/$', ''
                        if ((Test-ValidGcsBucketName $bClean) -and -not $discovered.Contains($bClean)) {
                            $discovered.Add($bClean)
                        }
                    }
                }
                $pageToken = if ($resp -and $resp.nextPageToken) { [string]$resp.nextPageToken } else { "" }
            } while (-not [string]::IsNullOrWhiteSpace($pageToken))
            if ($discovered.Count -gt 0) {
                $discovered.Sort()
                $Global:GcsBucketCache[$ProjectId] = @($discovered)
                return @($discovered)
            }
        } catch {}
    }
    return @()
}

function Get-CloudItems([string]$Prov, [string]$Buc, [string]$Pth, [bool]$DirOnly, [bool]$IsSrc) {
    $parsed = New-Object System.Collections.ArrayList; $seen = @{}
    if ($Prov -eq "GCS") {
        $preferRcloneGcs = ($Global:AppSettings.ForceRcloneGcs -or $Global:AppSettings.GcsAuthType -eq "ServiceAccount")

        function Invoke-RcloneGcsList {
            if (-not ($Global:RcloneExe -and (Test-Path -LiteralPath $Global:TempConfig))) { return $false }
            $trimmedPth = $Pth.Trim('/')
            $target = if ([string]::IsNullOrWhiteSpace($trimmedPth)) { "${Global:GcsBridgeName}:${Buc}" } else { "${Global:GcsBridgeName}:${Buc}/${trimmedPth}" }
            $args = "lsjson `"$target`" --max-depth 1 --no-mimetype --gcs-directory-markers --contimeout 15s --timeout 25s --config `"$Global:TempConfig`""
            $res = Execute-Cli-Result -cmdArgs $args -isRclone $true
            if ($res.ExitCode -eq 0) {
                $outData = if ($res.StdOut) { $res.StdOut.Trim() } else { "" }
                $firstChar = $outData.IndexOfAny([char[]]('[', '{'))
                $lastChar = $outData.LastIndexOfAny([char[]](']', '}'))
                if ($firstChar -ge 0 -and $lastChar -ge $firstChar) {
                    $jsonString = $outData.Substring($firstChar, $lastChar - $firstChar + 1)
                    try {
                        $result = ConvertFrom-Json -InputObject $jsonString
                        if ($result) {
                            $rArray = if ($result -is [array]) { $result } else { @($result) }
                            foreach ($i in $rArray) {
                                if ($null -eq $i -or [string]::IsNullOrWhiteSpace($i.Name)) { continue }
                                $rawDate = if ($i.ModTime) { try { [DateTime]::Parse($i.ModTime) } catch { [DateTime]::MinValue } } else { [DateTime]::MinValue }
                                if ($i.IsDir) {
                                    $leaf = "$($i.Name)/"
                                    if (-not $seen[$leaf]) {
                                        $seen[$leaf] = $true
                                        [void]$parsed.Add((New-BrowserListItem -Type 0 -Name $leaf -RawDate $rawDate))
                                    }
                                } else {
                                    if (-not $DirOnly) {
                                        $leaf = $i.Name
                                        if ($leaf -ne ".placeholder" -and -not [string]::IsNullOrWhiteSpace($leaf) -and -not $seen[$leaf]) {
                                            $seen[$leaf] = $true
                                            [void]$parsed.Add((New-BrowserListItem -Type 1 -Name $leaf -RawDate $rawDate))
                                        }
                                    }
                                }
                            }
                        }
                    } catch {}
                }
                return $true
            }
            return $false
        }

        function Invoke-GcsJsonApiList {
            $tok = Get-GcsBearerTokenCached $Buc
            if ([string]::IsNullOrWhiteSpace($tok)) { return $false }
            try {
                [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
                $trimmedPth = $Pth.Trim('/')
                $prefix = if ([string]::IsNullOrWhiteSpace($trimmedPth)) { "" } else { "$trimmedPth/" }
                $pageToken = ""
                $headers = @{ Authorization = "Bearer $tok" }
                $gotResponse = $false
                do {
                    $qParts = @("delimiter=%2F", "includeFoldersAsPrefixes=true", "maxResults=1000", "fields=nextPageToken%2Cprefixes%2Citems(name%2Cupdated)")
                    if (-not [string]::IsNullOrWhiteSpace($prefix)) { $qParts += ("prefix=" + [System.Uri]::EscapeDataString($prefix)) }
                    if (-not [string]::IsNullOrWhiteSpace($pageToken)) { $qParts += ("pageToken=" + [System.Uri]::EscapeDataString($pageToken)) }
                    $uri = "https://storage.googleapis.com/storage/v1/b/" + [System.Uri]::EscapeDataString($Buc) + "/o?" + ($qParts -join "&")
                    $resp = Invoke-RestMethod -Uri $uri -Headers $headers -Method Get -TimeoutSec 15 -ErrorAction Stop
                    $gotResponse = $true
                    if ($resp.prefixes) {
                        foreach ($pf in $resp.prefixes) {
                            $rel = [string]$pf
                            if (-not [string]::IsNullOrWhiteSpace($prefix) -and $rel.StartsWith($prefix)) { $rel = $rel.Substring($prefix.Length) }
                            $rel = $rel.Trim('/')
                            if (-not [string]::IsNullOrWhiteSpace($rel)) {
                                $leaf = "$rel/"
                                if (-not $seen[$leaf]) {
                                    $seen[$leaf] = $true
                                    [void]$parsed.Add((New-BrowserListItem -Type 0 -Name $leaf -RawDate ([DateTime]::MinValue)))
                                }
                            }
                        }
                    }
                    if ($resp.items) {
                        foreach ($it in $resp.items) {
                            $objName = [string]$it.name
                            if ([string]::IsNullOrWhiteSpace($objName) -or $objName -eq $prefix) { continue }
                            $rel = $objName
                            if (-not [string]::IsNullOrWhiteSpace($prefix) -and $rel.StartsWith($prefix)) { $rel = $rel.Substring($prefix.Length) }
                            $rawDate = if ($it.updated) { try { [DateTime]::Parse([string]$it.updated) } catch { [DateTime]::MinValue } } else { [DateTime]::MinValue }
                            if ($rel.EndsWith('/')) {
                                $dName = $rel.Trim('/')
                                if (-not [string]::IsNullOrWhiteSpace($dName)) {
                                    $leaf = "$dName/"
                                    if (-not $seen[$leaf]) {
                                        $seen[$leaf] = $true
                                        [void]$parsed.Add((New-BrowserListItem -Type 0 -Name $leaf -RawDate $rawDate))
                                    }
                                }
                            } elseif (-not $DirOnly) {
                                $leaf = $rel.TrimStart('/')
                                if ($leaf -ne ".placeholder" -and -not [string]::IsNullOrWhiteSpace($leaf) -and -not $seen[$leaf]) {
                                    $seen[$leaf] = $true
                                    [void]$parsed.Add((New-BrowserListItem -Type 1 -Name $leaf -RawDate $rawDate))
                                }
                            }
                        }
                    }
                    $pageToken = if ($resp.nextPageToken) { [string]$resp.nextPageToken } else { "" }
                } while (-not [string]::IsNullOrWhiteSpace($pageToken))
                return $gotResponse
            } catch {
                return $false
            }
        }

        # 0. Primary fast GCS JSON API listing (includes empty Console & Managed folders via includeFoldersAsPrefixes=true)
        if (Invoke-GcsJsonApiList) { return $parsed }

        # 1. When ForceRcloneGcs or ServiceAccount is active: use Rclone lsjson (--max-depth 1) and never fall through to gcloud/gsutil.
        if ($preferRcloneGcs) {
            [void](Invoke-RcloneGcsList)
            return $parsed
        }

        function Normalize-GcsCandidatePath([string]$LineValue) {
            $line = if ($LineValue) { $LineValue.Trim() } else { "" }
            if ([string]::IsNullOrWhiteSpace($line)) { return "" }

            if ($line -match '(?i)^(NAME|UPDATED|SIZE|ETAG|GENERATION|METAGENERATION)$') { return "" }
            if ($line -match '^(ERROR:|WARNING:|Operation\s+failed|AccessDenied|PERMISSION_DENIED|Requester Pays|At line:|\+\s|FullyQualifiedErrorId|CategoryInfo|CommandNotFoundException|Traceback)') { return "" }

            if ($line -match '^gs://') {
                return $line
            }

            if ($line -match '^https?://storage.googleapis.com/([^\s]+)$') {
                return ("gs://{0}" -f $Matches[1])
            }

            # Fallback for tabular object output where only relative object names are printed.
            if ($line -notmatch '^[-=]+$' -and $line -notmatch '^\d{4}-\d{2}-\d{2}\s') {
                $candidate = $line.TrimStart('/')
                if (-not [string]::IsNullOrWhiteSpace($candidate)) {
                    return ("gs://{0}/{1}" -f $Buc, $candidate)
                }
            }

            return ""
        }

        function Add-GcsPathItem([string]$CandidatePath, [DateTime]$RawDate = [DateTime]::MinValue) {
            $normalizedCandidate = Normalize-GcsCandidatePath $CandidatePath
            if ([string]::IsNullOrWhiteSpace($normalizedCandidate) -or $normalizedCandidate -notmatch '^gs://') { return }

            $bucketPrefix = "gs://$Buc/"
            if ($normalizedCandidate.StartsWith($bucketPrefix)) {
                $clean = $normalizedCandidate.Substring($bucketPrefix.Length)
            } elseif ($normalizedCandidate -eq ("gs://$Buc")) {
                $clean = ""
            } else {
                return
            }
            if ($clean -eq $Pth -or [string]::IsNullOrWhiteSpace($clean)) { return }

            $relativePath = $clean
            if (![string]::IsNullOrEmpty($Pth) -and $relativePath.StartsWith($Pth)) {
                $relativePath = $relativePath.Substring($Pth.Length)
            }
            $relativePath = $relativePath.TrimStart('/')
            if ([string]::IsNullOrWhiteSpace($relativePath)) { return }

            if ($relativePath -match '/') {
                $leaf = ($relativePath -split '/')[0] + "/"
                if (-not $seen[$leaf]) {
                    $seen[$leaf] = $true
                    [void]$parsed.Add((New-BrowserListItem -Type 0 -Name $leaf -RawDate $RawDate))
                }
            } else {
                if ($DirOnly) { return }
                $leaf = $relativePath
                if ($leaf -eq ".placeholder") { return }
                if ([string]::IsNullOrWhiteSpace($leaf)) { return }
                if (-not $seen[$leaf]) {
                    $seen[$leaf] = $true
                    [void]$parsed.Add((New-BrowserListItem -Type 1 -Name $leaf -RawDate $RawDate))
                }
            }
        }

        $cmbProjRef = if ($IsSrc) { $Global:CmbSrcProjList } else { $Global:CmbDstProjList }
        $Proj = if ($cmbProjRef.SelectedItem) { [string]$cmbProjRef.SelectedItem } else { $cmbProjRef.Text.Trim() }
        $projArg = Get-GcsProjectArg $Proj

        $fullUri = "gs://$Buc/$Pth"
        if (-not $fullUri.EndsWith('/')) { $fullUri += '/' }

        $lastGcsDiag = @()
        
        # gcloud storage ls supports only --format=gsutil in some SDK versions, so parse plain StdOut only.
        $lsRes = Execute-Cli-Result -cmdArgs (("storage ls `"$fullUri`" {0}" -f $projArg).Trim()) -isRclone $false
        $lastGcsDiag += $lsRes
        if ($lsRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($lsRes.StdOut)) {
            $rawLines = $lsRes.StdOut -split "`r?`n"
            foreach ($raw in $rawLines) {
                Add-GcsPathItem -CandidatePath $raw.Trim()
            }
        }

        if ($parsed.Count -eq 0) {
            # Secondary fallback using object listing for SDK variants where ls output is sparse.
            $prefixArg = ""
            $trimmedPrefix = $Pth.Trim('/')
            if (-not [string]::IsNullOrWhiteSpace($trimmedPrefix)) {
                $prefixArg = "--prefix=`"$trimmedPrefix/`""
            }

            $objCmd = (("storage objects list `"gs://$Buc`" {0} {1} --format=json(name,updated)" -f $prefixArg, $projArg).Trim())
            $objRes = Execute-Cli-Json -cmdArgs $objCmd -isRclone $false
            if ($objRes) {
                $oArray = if ($objRes -is [array]) { $objRes } else { @($objRes) }
                foreach ($obj in $oArray) {
                    $objName = if ($obj.name) { [string]$obj.name } else { "" }
                    if ([string]::IsNullOrWhiteSpace($objName)) { continue }
                    $updated = if ($obj.updated) { [string]$obj.updated } else { "" }
                    $rawDate = if (-not [string]::IsNullOrWhiteSpace($updated)) { try { [DateTime]::Parse($updated) } catch { [DateTime]::MinValue } } else { [DateTime]::MinValue }

                    Add-GcsPathItem -CandidatePath ("gs://{0}/{1}" -f $Buc, $objName) -RawDate $rawDate
                }
            } else {
                $objListRes = Execute-Cli-Result -cmdArgs (("storage objects list `"gs://$Buc`" {0} {1} --format=`"value(name)`"" -f $prefixArg, $projArg).Trim()) -isRclone $false
                $lastGcsDiag += $objListRes
                if ($objListRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($objListRes.StdOut)) {
                    foreach ($raw in ($objListRes.StdOut -split "`r?`n")) {
                        Add-GcsPathItem -CandidatePath $raw.Trim()
                    }
                }
            }
        }

        if ($parsed.Count -eq 0) {
            # Legacy fallback for environments where gcloud storage commands are unavailable.
            $gsutilUri = "gs://$Buc"
            $trimmedPrefix = $Pth.Trim('/')
            if (-not [string]::IsNullOrWhiteSpace($trimmedPrefix)) { $gsutilUri = "gs://$Buc/$trimmedPrefix" }
            if (-not $gsutilUri.EndsWith('/')) { $gsutilUri += '/' }

            $gsRes = Execute-Gsutil-Result -cmdArgs ("ls `"$gsutilUri`"")
            $lastGcsDiag += $gsRes
            if ($gsRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($gsRes.StdOut)) {
                foreach ($raw in ($gsRes.StdOut -split "`r?`n")) {
                    Add-GcsPathItem -CandidatePath $raw.Trim()
                }
            }

            if ($parsed.Count -eq 0) {
                $gsRecRes = Execute-Gsutil-Result -cmdArgs ("ls -r `"$gsutilUri**`"")
                $lastGcsDiag += $gsRecRes
                if ($gsRecRes.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($gsRecRes.StdOut)) {
                    foreach ($raw in ($gsRecRes.StdOut -split "`r?`n")) {
                        Add-GcsPathItem -CandidatePath $raw.Trim()
                    }
                }
            }
        }

        if ($parsed.Count -eq 0 -and -not $preferRcloneGcs) {
            # Fallback to Rclone lsjson (--gcs-directory-markers) if gcloud/gsutil returned nothing
            [void](Invoke-RcloneGcsList)
        }

        if ($Global:AppSettings.IsDebugMode -and $parsed.Count -eq 0) {
            Log-Message "DEBUG: GCS listing returned no visible entries for $fullUri" "Yellow"
            foreach ($diag in $lastGcsDiag) {
                if ($null -eq $diag) { continue }
                Log-Message ("DEBUG: GCS command exit={0} :: {1}" -f $diag.ExitCode, $diag.Command) "Yellow"
                if (-not [string]::IsNullOrWhiteSpace($diag.Output)) {
                    $preview = ($diag.Output -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 3)
                    foreach ($pLine in $preview) {
                        Log-Message ("DEBUG: {0}" -f $pLine.Trim()) "DarkGray"
                    }
                }
            }
        }
    } elseif ($Prov -eq "GDRIVE") {
        $projSel = if ($IsSrc) { $CmbSrcProjList.SelectedItem } else { $CmbDstProjList.SelectedItem }
        if ($projSel -eq "Shared Drive") {
            if ([string]::IsNullOrWhiteSpace($Buc) -or $Buc -match "^---") {
                return $parsed
            }
            if (-not $Global:DriveMap.ContainsKey($Buc)) {
                $d = Execute-Cli-Json -cmdArgs "backend drives `"${Global:RemoteName}:`" --config `"$Global:TempConfig`" --contimeout 15s --timeout 30s --json" -isRclone $true
                if ($d) {
                    $dArray = if ($d -is [array]) { $d } else { @($d) }
                    foreach ($i in $dArray) {
                        if ($i.name -and $i.id) { $Global:DriveMap[$i.name] = $i.id }
                    }
                }
            }
            if ($Global:DriveMap.ContainsKey($Buc)) {
                $target = "${Global:RemoteName},team_drive=$($Global:DriveMap[$Buc]):${Pth}"
            } else {
                return $parsed
            }
        } else {
            $target = "${Global:RemoteName}:${Pth}"
        }

        $args = "lsjson `"$target`" --config `"$Global:TempConfig`" --max-depth 1 --no-mimetype --drive-use-trash=false --drive-skip-shortcuts --drive-list-chunk=1000 --contimeout 15s --timeout 30s"
        if ($DirOnly) { $args += " --dirs-only" }

        $result = Execute-Cli-Json -cmdArgs $args -isRclone $true
        if ($result) { 
            $rArray = if ($result -is [array]) { $result } else { @($result) }
            foreach ($item in $rArray) { 
                if ($null -eq $item -or [string]::IsNullOrWhiteSpace($item.Name)) { continue }
                $rawDate = if ($item.ModTime) { try { [DateTime]::Parse($item.ModTime) } catch { [DateTime]::MinValue } } else { [DateTime]::MinValue }
                if ($item.IsDir) { 
                    $leaf = "$($item.Name)/"
                    if (-not $seen[$leaf]) {
                        $seen[$leaf] = $true
                        [void]$parsed.Add((New-BrowserListItem -Type 0 -Name $leaf -RawDate $rawDate))
                    }
                } else { 
                    $leaf = $item.Name
                    if (-not $seen[$leaf]) {
                        $seen[$leaf] = $true
                        [void]$parsed.Add((New-BrowserListItem -Type 1 -Name $leaf -RawDate $rawDate))
                    }
                }
            } 
        }
    }
    return $parsed
}

function Update-Directory([bool]$IsSrc) {
    if ($IsSrc) {
        if ($Global:IsLoadingSrcDir) { return }
        $Global:IsLoadingSrcDir = $true
    } else {
        if ($Global:IsLoadingDstDir) { return }
        $Global:IsLoadingDstDir = $true
    }

    try {
        $Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        
        $Prov = if ($IsSrc) { $Global:SrcProvider } else { $Global:DstProvider }
        $Pth  = if ($IsSrc) { $Global:SrcPath } else { $Global:DstPath }
        $LocP = if ($IsSrc) { $Global:SrcLocalPath } else { $Global:DstLocalPath }
        $Buc  = if ($IsSrc) { $CmbSrcBucList.Text } else { $CmbDstBucList.Text }
        
        $Lbx  = if ($IsSrc) { $LbxSrcDir } else { $LbxDstDir }
        $LblP = if ($IsSrc) { $LblSrcPath } else { $LblDstPath }
        $projSel = if ($IsSrc) { $CmbSrcProjList.SelectedItem } else { $CmbDstProjList.SelectedItem }

        $Lbx.Items.Clear()
        if (![string]::IsNullOrEmpty($Pth) -or ($Prov -eq "LOCAL" -and ![string]::IsNullOrEmpty($LocP) -and $LocP.Contains("\"))) {
            [void]$Lbx.Items.Add((New-BrowserListItem -Type -1 -Name ".."))
        }

        $rawParsedItems = New-Object System.Collections.ArrayList
        if ($Prov -eq "GCS" -or $Prov -eq "GDRIVE") {
            if ($Prov -eq "GCS" -and (-not (Test-ValidGcsBucketName $Buc))) {
                return
            }
            if ($Prov -eq "GDRIVE" -and $projSel -eq "Shared Drive" -and ([string]::IsNullOrWhiteSpace($Buc) -or $Buc -match "^---")) {
                $Lbx.Items.Clear()
                if ($IsSrc) { $ChkExclusions.Items.Clear() }
                $LblP.Text = "Path: / (Select a Shared Drive)"
                return
            }

            $LblP.Text = if ($Prov -eq "GCS") { "Path: gs://$Buc/$Pth (Loading...)" } else { "Path: /$Pth (Loading...)" }
            [System.Windows.Forms.Application]::DoEvents()
            # Ensures $IsSrc is correctly passed downward to identify the billing project
            $cloudItems = Get-CloudItems $Prov $Buc $Pth $false $IsSrc
            $LblP.Text = if ($Prov -eq "GCS") { "Path: gs://$Buc/$Pth" } else { "Path: /$Pth" }
            if ($cloudItems) {
                foreach ($ci in $cloudItems) {
                    [void]$rawParsedItems.Add($ci)
                }
            }
        } elseif ($Prov -eq "LOCAL") {
            $LblP.Text = "Path: $LocP"
            if (![string]::IsNullOrWhiteSpace($LocP) -and (Test-Path -LiteralPath $LocP)) {
                $items = Get-ChildItem -LiteralPath $LocP -Force -ErrorAction SilentlyContinue
                if ($null -ne $items) {
                    foreach ($item in $items) {
                        $rawDate = $item.LastWriteTime
                        if ($item.PSIsContainer) {
                            $leaf = "$($item.Name)/"
                            [void]$rawParsedItems.Add((New-BrowserListItem -Type 0 -Name $leaf -RawDate $rawDate))
                        } else {
                            [void]$rawParsedItems.Add((New-BrowserListItem -Type 1 -Name $item.Name -RawDate $rawDate))
                        }
                    }
                }
            }
        }

        $parsedItems = New-Object System.Collections.ArrayList
        foreach ($pItem in $rawParsedItems) {
            $rawName = $pItem.Name -replace '/$', ''
            if (-not ($IsSrc -and (Is-Filtered $rawName))) {
                [void]$parsedItems.Add($pItem)
            }
        }

        $Lbx.BeginUpdate()
        try {
            if ($parsedItems.Count -gt 0) {
                $srt = if ($IsSrc) { $CmbSrcSort.SelectedItem } else { $CmbSort.SelectedItem }
                switch ($srt) {
                    "Name (A-Z)" { $sorted = $parsedItems | Sort-Object Type, Name }
                    "Name (Z-A)" { $sorted = $parsedItems | Sort-Object Type, @{Expression='Name'; Descending=$true} }
                    "Date (New)" { $sorted = $parsedItems | Sort-Object Type, @{Expression='RawDate'; Descending=$true} }
                    "Date (Old)" { $sorted = $parsedItems | Sort-Object Type, RawDate }
                    default { $sorted = $parsedItems | Sort-Object Type, Name }
                }
                $parsedItems = $sorted
                foreach ($pItem in $parsedItems) { [void]$Lbx.Items.Add($pItem) }
            }
        } finally {
            $Lbx.EndUpdate()
        }
        
        if ($IsSrc) {
            $ChkExclusions.BeginUpdate()
            try {
                $ChkExclusions.Items.Clear()
                foreach ($d in $parsedItems) {
                    $rawName = $d.Name -replace '/$', ''
                    $prefix = if ($d.Type -eq 0) { "[DIR]  " } else { "[FILE] " }
                    [void]$ChkExclusions.Items.Add("$prefix$rawName", $true)
                }
            } finally {
                $ChkExclusions.EndUpdate()
            }
        }
        
        if ($Global:SrcProvider -ne "" -and $Global:DstProvider -ne "") { 
            if (-not $Global:LoadingHistory) { $BtnUpload.Enabled = $true } 
        }
    } finally {
        if ($Global:IsLoadingSrcDir) { if ($IsSrc) { $Global:IsLoadingSrcDir = $false } }
        if (-not $IsSrc) { $Global:IsLoadingDstDir = $false }
        if ($Prov -eq "GCS" -and $LblP.Text -like "* (Loading...)") { $LblP.Text = "Path: gs://$Buc/$Pth" }
        elseif ($Prov -eq "GDRIVE" -and $LblP.Text -like "* (Loading...)") { $LblP.Text = "Path: /$Pth" }
        $Form.Cursor = [System.Windows.Forms.Cursors]::Default
    }
}

function Get-SelectedProfileId {
    if ($DgvProfiles -and $DgvProfiles.SelectedRows.Count -gt 0) {
        return [string]$DgvProfiles.SelectedRows[0].Tag
    }
    return $Global:SelectedProfileId
}

function Get-ProfileById([string]$profileId) {
    if ([string]::IsNullOrWhiteSpace($profileId)) { return $null }
    return ($Global:Tasks | Where-Object { $_.Id -eq $profileId } | Select-Object -First 1)
}

function Format-ProfileEndpoint($p, [bool]$isSrc) {
    if (-not $p) { return "" }
    $prov = if ($isSrc) { $p.SrcProvider } else { $p.DstProvider }
    if ($prov -eq "LOCAL") {
        $loc = if ($isSrc) { $p.SrcLocal } else { $p.DstLocal }
        return "LOCAL: $loc"
    } elseif ($prov -eq "GCS") {
        $buc = if ($isSrc) { $p.SrcBuc } else { $p.DstBuc }
        $sub = if ($isSrc) { $p.SrcPath } else { $p.DstPath }
        $subTrim = if ($sub) { "/" + $sub.Trim('/') } else { "" }
        return "GCS: gs://$buc$subTrim"
    } elseif ($prov -eq "GDRIVE") {
        $drv = if ($isSrc) { $p.SrcBuc } else { $p.DstBuc }
        $sub = if ($isSrc) { $p.SrcPath } else { $p.DstPath }
        $prefix = if ($drv) { "GDRIVE ($drv)" } else { "GDRIVE (My Drive)" }
        return "${prefix}:/$sub"
    }
    return "Unconfigured"
}

function Get-SyncModeLabel([string]$mode) {
    switch ($mode) {
        "Mirror" { return "Mirror" }
        "Move" { return "Move" }
        "TwoWaySync" { return "2-Way Sync" }
        default { return "Backup" }
    }
}

function Get-ScheduledTaskName([string]$profileName) {
    $safe = ($profileName -replace '[^A-Za-z0-9_\-]', '_')
    if ($safe.Length -gt 48) { $safe = $safe.Substring(0, 48) }
    if ([string]::IsNullOrWhiteSpace($safe)) { $safe = "Profile" }
    return "DataTransferTool_$safe"
}

function Get-ProfileScheduleStatus([string]$profileName) {
    if ([string]::IsNullOrWhiteSpace($profileName)) { return [PSCustomObject]@{ Exists = $false; Summary = "Manual"; Detail = "Not scheduled (Manual)" } }
    $tn = Get-ScheduledTaskName $profileName
    try {
        $pInfo = New-Object System.Diagnostics.ProcessStartInfo
        $pInfo.FileName = "schtasks.exe"
        $pInfo.Arguments = "/Query /TN `"$tn`" /FO CSV /NH"
        $pInfo.RedirectStandardOutput = $true; $pInfo.RedirectStandardError = $true; $pInfo.UseShellExecute = $false; $pInfo.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($pInfo)
        $out = $p.StandardOutput.ReadToEnd().Trim()
        $p.WaitForExit()
        if ($p.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($out)) {
            $cols = $out -split '","'
            $nextRun = if ($cols.Count -ge 2) { $cols[1].Trim('"') } else { "Scheduled" }
            $state = if ($cols.Count -ge 3) { $cols[2].Trim('"') } else { "Ready" }
            return [PSCustomObject]@{ Exists = $true; Summary = $nextRun; Detail = "Scheduled ($tn) | State: $state | Next Run: $nextRun" }
        }
    } catch {}
    return [PSCustomObject]@{ Exists = $false; Summary = "Manual"; Detail = "Not scheduled (Manual)" }
}

function Set-ProfileSchedule([string]$profileName, [string]$freq, [string]$startTime, [string[]]$days) {
    $tn = Get-ScheduledTaskName $profileName
    if ($freq -match "Manual") {
        return (Remove-ProfileSchedule $profileName)
    }
    $exePath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $scriptPath = $PSCommandPath
    if ($exePath -and $exePath.EndsWith(".exe", [System.StringComparison]::OrdinalIgnoreCase) -and ($exePath -notmatch 'powershell\.exe$|pwsh\.exe$')) {
        $taskRun = "`"$exePath`" -RunProfile `"$profileName`""
    } else {
        $psExe = (Get-Command powershell.exe -ErrorAction SilentlyContinue).Source
        if (-not $psExe) { $psExe = "powershell.exe" }
        $sp = if ($scriptPath) { $scriptPath } else { Join-Path $Global:ScriptDir "data_transfer_tool.ps1" }
        $taskRun = "`"$psExe`" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$sp`" -RunProfile `"$profileName`""
    }
    $scArgs = @("/Create", "/F", "/TN", "`"$tn`"", "/TR", "`"$($taskRun -replace '"', '\"')`"")
    switch ($freq) {
        "Hourly" { $scArgs += @("/SC", "HOURLY", "/ST", $startTime) }
        "Daily" { $scArgs += @("/SC", "DAILY", "/ST", $startTime) }
        "Weekly" {
            $dStr = if ($days -and $days.Count -gt 0) { $days -join "," } else { "MON,TUE,WED,THU,FRI" }
            $scArgs += @("/SC", "WEEKLY", "/D", $dStr, "/ST", $startTime)
        }
        "At Logon" { $scArgs += @("/SC", "ONLOGON") }
    }
    try {
        $pInfo = New-Object System.Diagnostics.ProcessStartInfo
        $pInfo.FileName = "schtasks.exe"
        $pInfo.Arguments = ($scArgs -join " ")
        $pInfo.RedirectStandardOutput = $true; $pInfo.RedirectStandardError = $true; $pInfo.UseShellExecute = $false; $pInfo.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($pInfo)
        $out = $p.StandardOutput.ReadToEnd(); $err = $p.StandardError.ReadToEnd()
        $p.WaitForExit()
        if ($p.ExitCode -eq 0) {
            return [PSCustomObject]@{ Ok = $true; Message = "Schedule '$tn' applied successfully." }
        }
        return [PSCustomObject]@{ Ok = $false; Message = "schtasks failed ($($p.ExitCode)): $err $out" }
    } catch {
        return [PSCustomObject]@{ Ok = $false; Message = $_.Exception.Message }
    }
}

function Remove-ProfileSchedule([string]$profileName) {
    $tn = Get-ScheduledTaskName $profileName
    try {
        $pInfo = New-Object System.Diagnostics.ProcessStartInfo
        $pInfo.FileName = "schtasks.exe"
        $pInfo.Arguments = "/Delete /TN `"$tn`" /F"
        $pInfo.RedirectStandardOutput = $true; $pInfo.RedirectStandardError = $true; $pInfo.UseShellExecute = $false; $pInfo.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($pInfo)
        $p.WaitForExit()
        return [PSCustomObject]@{ Ok = $true; Message = "Schedule removed (Manual)." }
    } catch {
        return [PSCustomObject]@{ Ok = $false; Message = $_.Exception.Message }
    }
}

function Update-ActionButtonStates {
    $selId = Get-SelectedProfileId
    $p = Get-ProfileById $selId
    $hasSel = ($null -ne $p)
    $job = if ($hasSel -and $Global:ActiveJobs.ContainsKey($selId)) { $Global:ActiveJobs[$selId] } else { $null }
    $isRunning = ($null -ne $job -and -not $job.IsPaused)
    $isPaused = ($null -ne $job -and $job.IsPaused)
    $qIdx = if ($hasSel) { $Global:TransferQueue.IndexOf($selId) } else { -1 }

    $BtnRunNow.Enabled = $hasSel -and (-not $isRunning)
    $BtnRunNow.Text = if ($isPaused) { "RESUME" } elseif ($hasSel -and $p.Status -in @("Error","Aborted","Auth Expired")) { "RESUME" } else { "RUN" }
    $BtnSimRun.Enabled = $hasSel -and ($null -eq $job)
    $BtnPause.Enabled = ($null -ne $job)
    $BtnPause.Text = if ($isPaused) { "RESUME" } else { "PAUSE" }
    $BtnStop.Enabled = ($null -ne $job)

    $BtnQueueAdd.Enabled = $hasSel -and ($null -eq $job) -and ($qIdx -lt 0)
    $BtnQueueUp.Enabled = ($qIdx -gt 0)
    $BtnQueueDown.Enabled = ($qIdx -ge 0 -and $qIdx -lt ($Global:TransferQueue.Count - 1))
    $BtnQueueNext.Enabled = ($qIdx -gt 0)
    $BtnQueueRemove.Enabled = ($qIdx -ge 0)

    $TbModify.Enabled = $hasSel -and ($null -eq $job)
    $TbRun.Enabled = $BtnRunNow.Enabled
    $TbRun.Text = if ($isPaused) { "Resume" } else { "Run" }
    $TbSimRun.Enabled = $BtnSimRun.Enabled
    $TbQueueAdd.Enabled = $BtnQueueAdd.Enabled
    $TbPause.Enabled = $BtnPause.Enabled
    $TbPause.Text = if ($isPaused) { "Resume" } else { "Pause" }
    $TbStop.Enabled = $BtnStop.Enabled
    $TbDelete.Enabled = $hasSel -and ($null -eq $job)
    $hasFailedFile = ($hasSel -and $p.PSObject.Properties['FailedListPath'] -and $p.FailedListPath -and [System.IO.File]::Exists($p.FailedListPath) -and ((New-Object System.IO.FileInfo($p.FailedListPath)).Length -gt 0))
    $hasFailedCsv = ($hasSel -and (($p.PSObject.Properties['FailedCount'] -and [int]$p.FailedCount -gt 0) -or ($Global:ActiveStoreRef -and $Global:ActiveStoreRef.FailedCount -gt 0 -and $p.PSObject.Properties['CsvLogPath'] -and $p.CsvLogPath -and [System.IO.File]::Exists($p.CsvLogPath))))
    $hasFailed = ($hasSel -and $null -eq $job -and ($hasFailedFile -or $hasFailedCsv))
    $TbRetryFailed.Enabled = $hasFailed
    $MiRetryFailed.Enabled = $hasFailed
    $CtxRetryFailed.Enabled = $hasFailed

    $activeCnt = 0; $pausedCnt = 0
    foreach ($k in $Global:ActiveJobs.Keys) {
        if ($Global:ActiveJobs[$k].IsPaused) { $pausedCnt++ } else { $activeCnt++ }
    }
    $LblStatusSummary.Text = "Active: $activeCnt  |  Paused: $pausedCnt  |  Queued: $($Global:TransferQueue.Count)  |  Profiles: $($Global:Tasks.Count)"
    $TrayIcon.Text = "Data Transfer Tool v$($Global:AppVersion) (Active: $activeCnt, Paused: $pausedCnt, Queued: $($Global:TransferQueue.Count))"
}

function Sync-GroupDropdowns {
    $groups = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    [void]$groups.Add("Default")
    foreach ($t in $Global:Tasks) {
        if ($t -and $t.PSObject.Properties['Group'] -and -not [string]::IsNullOrWhiteSpace($t.Group)) { [void]$groups.Add($t.Group) }
    }
    $sortedGroups = @($groups | Sort-Object)
    $curFilter = if ($CmbGroupFilter.SelectedItem) { [string]$CmbGroupFilter.SelectedItem } else { "All Groups" }
    $CmbGroupFilter.BeginUpdate()
    try {
        $CmbGroupFilter.Items.Clear()
        [void]$CmbGroupFilter.Items.Add("All Groups")
        foreach ($g in $sortedGroups) { [void]$CmbGroupFilter.Items.Add($g) }
        if ($CmbGroupFilter.Items.Contains($curFilter)) { $CmbGroupFilter.SelectedItem = $curFilter } else { $CmbGroupFilter.SelectedIndex = 0 }
    } finally { $CmbGroupFilter.EndUpdate() }

    $curProfG = $CmbProfGroup.Text
    $CmbProfGroup.BeginUpdate()
    try {
        $CmbProfGroup.Items.Clear()
        foreach ($g in $sortedGroups) { [void]$CmbProfGroup.Items.Add($g) }
        $CmbProfGroup.Text = if ([string]::IsNullOrWhiteSpace($curProfG)) { "Default" } else { $curProfG }
    } finally { $CmbProfGroup.EndUpdate() }
}

function Sync-TasksToUI {
    $Global:SyncingGrid = $true
    try {
        $prevSelId = Get-SelectedProfileId
        Sync-GroupDropdowns
        $grpFilter = if ($CmbGroupFilter.SelectedItem) { [string]$CmbGroupFilter.SelectedItem } else { "All Groups" }
        $searchQ = if ($TxtProfileSearch) { $TxtProfileSearch.Text.Trim().ToLowerInvariant() } else { "" }

        $DgvProfiles.Rows.Clear()
        $rowToSelect = -1
        foreach ($t in $Global:Tasks) {
            if (-not $t) { continue }
            [void](Ensure-ProfileSchema $t)
            if ($grpFilter -ne "All Groups" -and $t.Group -ne $grpFilter) { continue }
            $routeStr = "$(Format-ProfileEndpoint $t $true)  ->  $(Format-ProfileEndpoint $t $false)"
            if (-not [string]::IsNullOrEmpty($searchQ)) {
                $hay = "$($t.Name) $($t.Group) $($t.SyncMode) $routeStr $($t.Status)".ToLowerInvariant()
                if ($hay.IndexOf($searchQ, [System.StringComparison]::Ordinal) -lt 0) { continue }
            }

            $job = if ($Global:ActiveJobs.ContainsKey($t.Id)) { $Global:ActiveJobs[$t.Id] } else { $null }
            $qIdx = $Global:TransferQueue.IndexOf($t.Id)
            if ($job) {
                $statusTxt = if ($job.IsPaused) { "Paused" } else { "Running" }
                $progTxt = if ($job.TotalItems -gt 0) {
                    $done = $job.Copied + $job.Skipped + $job.Failed
                    $pmSync = Get-JobProgressMetrics $job
                    if ($job.IsPaused) { "$($pmSync.Percent)% (Paused)" } else { $pmSync.GridText }
                    # progress text returned above
                } else {
                    if ($job.IsPaused) { "Paused ($($job.Copied) copied)" } elseif ($job.LastSpeed) { "$($job.Copied) files | $($job.LastSpeed)" } else { "$($job.Copied) files" }
                }
            } elseif ($qIdx -ge 0) {
                $statusTxt = "Queued (#$($qIdx + 1))"
                $progTxt = "Waiting in queue"
            } else {
                $statusTxt = if ($t.Status) { $t.Status } else { "Ready" }
                $progTxt = if ($t.Status -eq "Completed") { if ($t.CumulativeCopied -gt 0) { "100% ($($t.CumulativeCopied) copied)" } else { "Completed" } } elseif ($t.FailedCount -gt 0) { "$($t.FailedCount) failed" } else { "---" }
            }

            $lastRun = if ($t.CompleteDate) { $t.CompleteDate } elseif ($t.StartDate) { $t.StartDate } else { "Never" }
            $schedTxt = if ($t.ScheduleSummary) { $t.ScheduleSummary } else { "Manual" }

            $rIdx = $DgvProfiles.Rows.Add($t.Name, $t.Group, (Get-SyncModeLabel $t.SyncMode), $statusTxt, $progTxt, $lastRun, $schedTxt, $routeStr)
            $row = $DgvProfiles.Rows[$rIdx]
            $row.Tag = $t.Id

            $stCell = $row.Cells[3]
            if ($statusTxt -eq "Running") { $stCell.Style.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::Cyan } else { [System.Drawing.Color]::RoyalBlue } }
            elseif ($statusTxt -eq "Paused") { $stCell.Style.ForeColor = [System.Drawing.Color]::DarkGoldenrod }
            elseif ($statusTxt -like "Queued*") { $stCell.Style.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::MediumOrchid } else { [System.Drawing.Color]::Purple } }
            elseif ($statusTxt -eq "Completed") { $stCell.Style.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightGreen } else { [System.Drawing.Color]::DarkGreen } }
            elseif ($statusTxt -in @("Error","Auth Expired")) { $stCell.Style.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightCoral } else { [System.Drawing.Color]::Crimson } }
            elseif ($statusTxt -eq "Aborted") { $stCell.Style.ForeColor = [System.Drawing.Color]::DarkOrange }

            if ($t.Id -eq $prevSelId) { $rowToSelect = $rIdx }
        }
        if ($rowToSelect -ge 0 -and $rowToSelect -lt $DgvProfiles.Rows.Count) {
            $DgvProfiles.Rows[$rowToSelect].Selected = $true
        } elseif ($DgvProfiles.Rows.Count -gt 0 -and -not $prevSelId) {
            $DgvProfiles.Rows[0].Selected = $true
            $Global:SelectedProfileId = [string]$DgvProfiles.Rows[0].Tag
        }
    } finally {
        $Global:SyncingGrid = $false
        Update-ActionButtonStates
    }
}

$Global:ProfileStoreCache = [ordered]@{}
$Global:PendingCsvReqId = 0
$Global:CsvLoadTimer = New-Object System.Windows.Forms.Timer
$Global:CsvLoadTimer.Interval = 60
$Global:CsvLoadTimer.Add_Tick({
    if ($Global:PendingCsvReqId -le 0) { $Global:CsvLoadTimer.Stop(); return }
    if ([DataTransferTool.TransferEventStore]::AsyncCompletedId -eq $Global:PendingCsvReqId) {
        $Global:CsvLoadTimer.Stop()
        $Global:PendingCsvReqId = 0
        $resStore = [DataTransferTool.TransferEventStore]::AsyncResultStore
        $resKey = [DataTransferTool.TransferEventStore]::AsyncResultCacheKey
        $resPid = [DataTransferTool.TransferEventStore]::AsyncResultProfileId
        if ($resStore -and -not [string]::IsNullOrEmpty($resKey)) {
            if ($Global:ProfileStoreCache.Contains($resKey)) { $Global:ProfileStoreCache.Remove($resKey) }
            while ($Global:ProfileStoreCache.Count -ge 10) { $Global:ProfileStoreCache.RemoveAt(0) }
            $Global:ProfileStoreCache[$resKey] = $resStore
        }
        if ($resStore -and $resPid -eq $Global:SelectedProfileId -and -not $Global:ActiveJobs.ContainsKey($resPid)) {
            $Global:ActiveStoreRef = $resStore
            Refresh-DetailsGrid $false
            Update-ActionButtonStates
        }
    }
})

function Get-LogFileTailFast([string]$filePath, [int]$maxLines = 300, [int]$maxBytes = 65536) {
    if ([string]::IsNullOrWhiteSpace($filePath) -or -not [System.IO.File]::Exists($filePath)) { return "" }
    try {
        $fs = New-Object System.IO.FileStream($filePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $len = $fs.Length
            if ($len -le 0) { return "" }
            $truncated = $false
            if ($len -gt $maxBytes) {
                [void]$fs.Seek(($len - $maxBytes), [System.IO.SeekOrigin]::Begin)
                $truncated = $true
            }
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
            if ($truncated) { [void]$sr.ReadLine() }
            $chunk = $sr.ReadToEnd()
            $sr.Close()
        } finally { $fs.Close() }
        if ([string]::IsNullOrEmpty($chunk)) { return "" }
        $lines = ($chunk -replace "`r`n", "`n" -replace "`r", "`n") -split "`n"
        if ($lines.Count -gt $maxLines) {
            $lines = $lines[($lines.Count - $maxLines)..($lines.Count - 1)]
            $truncated = $true
        }
        $body = ($lines -join "`r`n")
        if ($truncated) {
            return ("... [Showing last $($lines.Count) lines of raw log. Click 'Open TXT' for full file: $filePath] ...`r`n" + $body)
        }
        return $body
    } catch { return "" }
}

function Select-ProfileInBottomPane([string]$profileId) {
    $Global:SelectedProfileId = $profileId
    $Global:CurrentTaskId = $profileId
    $Global:PendingCsvReqId = 0
    $Global:CsvLoadTimer.Stop()
    $p = Get-ProfileById $profileId
    if (-not $p) {
        $RtbLog.Clear()
        $Global:ActiveStoreRef = $Global:EventStore
        $Global:EventStore.Reset()
        Refresh-DetailsGrid $false
        $PrgTotal.Value = 0; $LblProgress.Text = "Overall Progress (0%):"; $LblFolderCount.Text = "Item(s): 0 out of 0"
        Update-ActionButtonStates
        return
    }
    if ($Global:ActiveJobs.ContainsKey($profileId)) {
        $job = $Global:ActiveJobs[$profileId]
        $Global:ActiveStoreRef = $job.EventStore
        $Global:ActiveCsvLogPath = $job.CsvLogPath
        $Global:ActiveHtmlLogPath = $job.HtmlLogPath
        $RtbLog.Clear()
        if ($job.RawTailLines.Count -gt 0) { $RtbLog.Text = ($job.RawTailLines -join "`r`n") }
        Refresh-DetailsGrid $true
        $done = $job.Copied + $job.Skipped + $job.Failed
        if ($job.TotalItems -gt 0) {
            $pmSel = Get-JobProgressMetrics $job
            $pct = $pmSel.Percent
            $PrgTotal.Style = "Continuous"; $PrgTotal.Value = $pct
            $LblProgress.Text = if ($job.IsPaused) { "Paused ($($p.Name)): $pct%" } else { "Progress ($($p.Name)): $pct%$($pmSel.EtaText)" }
            $LblFolderCount.Text = $pmSel.ItemLabel
        } else {
            $PrgTotal.Style = if ($job.IsPaused) { "Continuous" } else { "Marquee" }
            $LblProgress.Text = if ($job.IsPaused) { "Paused ($($p.Name))" } else { "Running ($($p.Name))..." }
            $LblFolderCount.Text = "Item(s) Processed: $done"
        }
    } else {
        $Global:ActiveCsvLogPath = if ($p.PSObject.Properties['CsvLogPath']) { $p.CsvLogPath } else { "" }
        $Global:ActiveHtmlLogPath = if ($p.PSObject.Properties['HtmlLogPath']) { $p.HtmlLogPath } else { "" }
        $RtbLog.Clear()
        $tailText = if ($p.PSObject.Properties['LogFilePath'] -and $p.LogFilePath) { Get-LogFileTailFast -filePath $p.LogFilePath -maxLines 300 } else { "" }
        if (-not [string]::IsNullOrWhiteSpace($tailText)) {
            $RtbLog.Text = $tailText
        } elseif ($p.LogData) {
            $RtbLog.Text = Get-LogTailPreview -rawLog $p.LogData -maxLines 300 -logFilePath $p.LogFilePath
        } else {
            $RtbLog.Text = "No execution logs yet for profile '$($p.Name)'."
        }
        $PrgTotal.Style = "Continuous"
        $PrgTotal.Value = if ($p.Status -eq "Completed") { 100 } else { 0 }
        $LblProgress.Text = "Status ($($p.Name)): $($p.Status)"
        $LblFolderCount.Text = if ($p.TotalSourceItems -gt 0) { "Source Items: $($p.TotalSourceItems) | Copied: $($p.CumulativeCopied)" } else { "Item(s): 0 out of 0" }

        $loadedFromCache = $false
        if ($Global:ActiveCsvLogPath -and [System.IO.File]::Exists($Global:ActiveCsvLogPath)) {
            $fiCsv = New-Object System.IO.FileInfo($Global:ActiveCsvLogPath)
            $cKey = "$($Global:ActiveCsvLogPath)|$($fiCsv.LastWriteTimeUtc.Ticks)|$($fiCsv.Length)"
            if ($Global:ProfileStoreCache.Contains($cKey)) {
                $Global:ActiveStoreRef = $Global:ProfileStoreCache[$cKey]
                Refresh-DetailsGrid $false
                $loadedFromCache = $true
            } else {
                $Global:ActiveStoreRef = $Global:EventStore
                $Global:EventStore.Reset()
                Refresh-DetailsGrid $false
                $LblEventStats.Text = "Loading log details in background..."
                $Global:PendingCsvReqId = [DataTransferTool.TransferEventStore]::StartAsyncCsvLoad($Global:ActiveCsvLogPath, 2500, $profileId, $cKey)
                $Global:CsvLoadTimer.Start()
                $loadedFromCache = $true
            }
        }
        if (-not $loadedFromCache) {
            $Global:ActiveStoreRef = $Global:EventStore
            $Global:EventStore.Reset()
            Refresh-DetailsGrid $false
        }
    }
    Update-ActionButtonStates
}

function Load-TaskToUI($taskId, [bool]$IsReadOnly, [bool]$IsDuplicate = $false) {
    Select-ProfileInBottomPane $taskId
}

function Update-TaskStatus($taskId, $status) {
    $t = Get-ProfileById $taskId
    if ($t) { $t.Status = $status; Save-Tasks; Sync-TasksToUI }
}

# --- PROFILE EDITOR DIALOG LOGIC ---
$Global:EditingProfileId = $null
$Global:EditorSaveAndQueue = $false

function Show-ProfileEditor([string]$editId = "", [bool]$isDuplicate = $false) {
    $Global:LoadingHistory = $true
    $Global:EditorSaveAndQueue = $false
    $existing = if ($editId) { Get-ProfileById $editId } else { $null }
    if ($existing -and -not $isDuplicate) {
        $Global:EditingProfileId = $existing.Id
        $ProfileEditorForm.Text = "Modify Profile - $($existing.Name)"
    } else {
        $Global:EditingProfileId = $null
        $ProfileEditorForm.Text = if ($isDuplicate -and $existing) { "Duplicate Profile - $($existing.Name)" } else { "New Transfer Profile" }
    }

    Sync-GroupDropdowns
    if ($existing) {
        [void](Ensure-ProfileSchema $existing)
        $TxtProfName.Text = if ($isDuplicate) { "$($existing.Name) (Copy)" } else { $existing.Name }
        $Global:TxtTaskName.Text = $TxtProfName.Text
        $CmbProfGroup.Text = $existing.Group
        $CmbProfSyncMode.SelectedIndex = switch ($existing.SyncMode) { "Mirror" { 1 } "Move" { 2 } "TwoWaySync" { 3 } default { 0 } }
        $CmbProfEngine.SelectedIndex = if ($existing.EnginePreference -eq "ForceRclone") { 1 } else { 0 }
        $CmbProfThreads.SelectedIndex = if ($existing.ProfileThreads -ge 1 -and $existing.ProfileThreads -le 16) { [int]$existing.ProfileThreads } else { 0 }
        $NumMaxDelete.Value = [math]::Min(100, [math]::Max(1, [int]$existing.MaxDeletePercent))
        $CmbConflictPolicy.SelectedIndex = switch ($existing.ConflictPolicy) { "larger" { 1 } "path1" { 2 } "path2" { 3 } default { 0 } }
        $ChkForceResync.Checked = (-not [bool]$existing.BisyncInitialized)

        $Global:CustomFilters = if ($existing.CustomFilters) { @($existing.CustomFilters -split "\|" | Where-Object { $_ }) } else { @($Global:DefaultFilters) }
        $CmbSrcProvider.SelectedIndex = [int]$existing.SrcProvIdx; $Global:SrcProvider = $existing.SrcProvider; $Global:SrcPath = $existing.SrcPath; $Global:SrcLocalPath = $existing.SrcLocal; $Global:SrcIsFile = [bool]$existing.SrcIsFile
        if ($existing.SrcProvider -eq "GCS") {
            if ($existing.SrcProj) { if (-not $CmbSrcProjList.Items.Contains($existing.SrcProj)) { [void]$CmbSrcProjList.Items.Add($existing.SrcProj) }; $CmbSrcProjList.SelectedItem = $existing.SrcProj }
            if ($existing.SrcBuc) {
                if ($existing.SrcProj -eq "[ No Project ID (Manual) ]") { $CmbSrcBucList.Text = $existing.SrcBuc }
                else { if (-not $CmbSrcBucList.Items.Contains($existing.SrcBuc)) { [void]$CmbSrcBucList.Items.Add($existing.SrcBuc) }; $CmbSrcBucList.SelectedItem = $existing.SrcBuc }
            }
            $CmbSrcProjList.Enabled = $true; $CmbSrcBucList.Enabled = $true
        } elseif ($existing.SrcProvider -eq "GDRIVE") {
            if ($CmbSrcProjList.Items.Count -gt [int]$existing.SrcDriveType) { $CmbSrcProjList.SelectedIndex = [int]$existing.SrcDriveType }
            $CmbSrcProjList.Enabled = $true
            if ([int]$existing.SrcDriveType -eq 1) {
                if ($existing.SrcBuc) {
                    if ($existing.PSObject.Properties['SrcDriveId'] -and -not [string]::IsNullOrWhiteSpace($existing.SrcDriveId)) { $Global:DriveMap[$existing.SrcBuc] = [string]$existing.SrcDriveId }
                    if (-not $CmbSrcBucList.Items.Contains($existing.SrcBuc)) { [void]$CmbSrcBucList.Items.Add($existing.SrcBuc) }
                    $CmbSrcBucList.SelectedItem = $existing.SrcBuc
                }
                $CmbSrcBucList.Visible = $true; $CmbSrcBucList.Enabled = $true
            }
        }

        $CmbDstProvider.SelectedIndex = [int]$existing.DstProvIdx; $Global:DstProvider = $existing.DstProvider; $Global:DstPath = $existing.DstPath; $Global:DstLocalPath = $existing.DstLocal
        if ($existing.DstProvider -eq "GCS") {
            if ($existing.DstProj) { if (-not $CmbDstProjList.Items.Contains($existing.DstProj)) { [void]$CmbDstProjList.Items.Add($existing.DstProj) }; $CmbDstProjList.SelectedItem = $existing.DstProj }
            if ($existing.DstBuc) {
                if ($existing.DstProj -eq "[ No Project ID (Manual) ]") { $CmbDstBucList.Text = $existing.DstBuc }
                else { if (-not $CmbDstBucList.Items.Contains($existing.DstBuc)) { [void]$CmbDstBucList.Items.Add($existing.DstBuc) }; $CmbDstBucList.SelectedItem = $existing.DstBuc }
            }
            $CmbDstProjList.Enabled = $true; $CmbDstBucList.Enabled = $true
        } elseif ($existing.DstProvider -eq "GDRIVE") {
            if ($CmbDstProjList.Items.Count -gt [int]$existing.DstDriveType) { $CmbDstProjList.SelectedIndex = [int]$existing.DstDriveType }
            $CmbDstProjList.Enabled = $true
            if ([int]$existing.DstDriveType -eq 1) {
                if ($existing.DstBuc) {
                    if ($existing.PSObject.Properties['DstDriveId'] -and -not [string]::IsNullOrWhiteSpace($existing.DstDriveId)) { $Global:DriveMap[$existing.DstBuc] = [string]$existing.DstDriveId }
                    if (-not $CmbDstBucList.Items.Contains($existing.DstBuc)) { [void]$CmbDstBucList.Items.Add($existing.DstBuc) }
                    $CmbDstBucList.SelectedItem = $existing.DstBuc
                }
                $CmbDstBucList.Visible = $true; $CmbDstBucList.Enabled = $true
            }
        }

        $ChkProfIncGlobal.Checked = if ($existing.PSObject.Properties['IncludeGlobalFilters']) { [bool]$existing.IncludeGlobalFilters } else { $true }
        $LbxProfFilters.Items.Clear()
        foreach ($cf in $Global:CustomFilters) { [void]$LbxProfFilters.Items.Add($cf) }

        if ($Global:SrcProvider) { Update-Directory $true }
        if ($Global:DstProvider) { Update-Directory $false; $BtnDstRef.Enabled = $true; $BtnDstNewF.Enabled = $true }
        $savedExclusions = if ($existing.Exclusions) { $existing.Exclusions -split "\|" } else { @() }
        for ($i = 0; $i -lt $ChkExclusions.Items.Count; $i++) {
            $rawItem = $ChkExclusions.Items[$i] -replace '^\[DIR\]\s+|^\[FILE\]\s+', ''
            if ($savedExclusions -contains $rawItem) { $ChkExclusions.SetItemChecked($i, $false) }
        }
        $scInfo = Get-ProfileScheduleStatus $TxtProfName.Text
        $LblSchedStatus.Text = "Current Task Scheduler Status: $($scInfo.Detail)"
    } else {
        $TxtProfName.Text = ""
        $Global:TxtTaskName.Text = ""
        $CmbProfGroup.Text = "Default"
        $CmbProfSyncMode.SelectedIndex = 0
        $CmbProfEngine.SelectedIndex = 0
        $CmbProfThreads.SelectedIndex = 0
        $NumMaxDelete.Value = 25
        $CmbConflictPolicy.SelectedIndex = 0
        $ChkForceResync.Checked = $true
        $Global:CustomFilters = if ($Global:AppSettings.CustomFilters.Count -gt 0) { @($Global:AppSettings.CustomFilters) } else { @($Global:DefaultFilters) }
        $LbxProfFilters.Items.Clear()
        foreach ($cf in $Global:CustomFilters) { [void]$LbxProfFilters.Items.Add($cf) }
        $Global:SrcProvider = ""; $Global:DstProvider = ""; $Global:SrcPath = ""; $Global:DstPath = ""; $Global:SrcLocalPath = ""; $Global:DstLocalPath = ""; $Global:SrcIsFile = $false
        $CmbSrcProvider.SelectedIndex = 0; $CmbDstProvider.SelectedIndex = 0
        $ChkExclusions.Items.Clear()
        $LbxSrcDir.Items.Clear(); $LbxDstDir.Items.Clear()
        $LblSchedStatus.Text = "Current Task Scheduler Status: Save profile first, then apply schedule."
    }

    $Global:LoadingHistory = $false
    $TvProfileNav.SelectedNode = $TvProfileNav.Nodes["General"]
    Update-Theme
    $res = $ProfileEditorForm.ShowDialog($Form)
    if ($res -eq "OK") {
        Sync-TasksToUI
        if ($Global:SelectedProfileId) { Select-ProfileInBottomPane $Global:SelectedProfileId }
        if ($Global:EditorSaveAndQueue -and $Global:SelectedProfileId) {
            Add-ProfileToQueue $Global:SelectedProfileId
        }
    }
}

function Save-ProfileFromEditor {
    $pName = $TxtProfName.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($pName)) {
        [System.Windows.Forms.MessageBox]::Show("Please enter a Profile Name under '1. General'.", "Missing Profile Name", "OK", "Warning") | Out-Null
        $TvProfileNav.SelectedNode = $TvProfileNav.Nodes["General"]
        return $false
    }
    if ([string]::IsNullOrWhiteSpace($Global:SrcProvider) -or [string]::IsNullOrWhiteSpace($Global:DstProvider)) {
        [System.Windows.Forms.MessageBox]::Show("Please configure both Source and Destination under '2. Source & Destination'.", "Missing Endpoints", "OK", "Warning") | Out-Null
        $TvProfileNav.SelectedNode = $TvProfileNav.Nodes["Endpoints"]
        return $false
    }
    if ($Global:SrcProvider -eq "LOCAL" -and -not $Global:SrcLocalPath) { [System.Windows.Forms.MessageBox]::Show("Select a Local Source folder.", "Missing Source", "OK", "Warning") | Out-Null; $TvProfileNav.SelectedNode = $TvProfileNav.Nodes["Endpoints"]; return $false }
    if ($Global:DstProvider -eq "LOCAL" -and -not $Global:DstLocalPath) { [System.Windows.Forms.MessageBox]::Show("Select a Local Destination folder.", "Missing Target", "OK", "Warning") | Out-Null; $TvProfileNav.SelectedNode = $TvProfileNav.Nodes["Endpoints"]; return $false }
    if ($Global:SrcProvider -eq "GCS" -and -not (Test-ValidGcsBucketName $CmbSrcBucList.Text)) { [System.Windows.Forms.MessageBox]::Show("Select or enter a valid Source GCS Bucket.", "Invalid Source Bucket", "OK", "Warning") | Out-Null; $TvProfileNav.SelectedNode = $TvProfileNav.Nodes["Endpoints"]; return $false }
    if ($Global:DstProvider -eq "GCS" -and -not (Test-ValidGcsBucketName $CmbDstBucList.Text)) { [System.Windows.Forms.MessageBox]::Show("Select or enter a valid Target GCS Bucket.", "Invalid Target Bucket", "OK", "Warning") | Out-Null; $TvProfileNav.SelectedNode = $TvProfileNav.Nodes["Endpoints"]; return $false }

    $existing = if ($Global:EditingProfileId) { Get-ProfileById $Global:EditingProfileId } else { $null }
    $excList = @(); $incItems = @()
    if ($ChkExclusions.Items.Count -gt 0) {
        for ($i = 0; $i -lt $ChkExclusions.Items.Count; $i++) {
            $rawItem = $ChkExclusions.Items[$i] -replace '^\[DIR\]\s+|^\[FILE\]\s+', ''
            $isDir = $ChkExclusions.Items[$i].StartsWith("[DIR]")
            if (-not $ChkExclusions.GetItemChecked($i)) { $excList += $rawItem }
            else { $incItems += [PSCustomObject]@{ Name = $rawItem; IsDir = $isDir } }
        }
    } elseif ($existing) {
        if ($existing.Exclusions) { $excList = @($existing.Exclusions -split "\|" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }
        if ($existing.PSObject.Properties['IncludedItems'] -and $existing.IncludedItems) { $incItems = @($existing.IncludedItems) }
    }
    $profFilters = @()
    foreach ($it in $LbxProfFilters.Items) { $profFilters += [string]$it }
    $Global:CustomFilters = $profFilters

    $syncMode = switch ($CmbProfSyncMode.SelectedIndex) { 1 { "Mirror" } 2 { "Move" } 3 { "TwoWaySync" } default { "Backup" } }
    $conflictPol = switch ($CmbConflictPolicy.SelectedIndex) { 1 { "larger" } 2 { "path1" } 3 { "path2" } default { "newer" } }
    $engPref = if ($CmbProfEngine.SelectedIndex -eq 1) { "ForceRclone" } else { "Auto" }
    $pThreads = if ($CmbProfThreads.SelectedIndex -gt 0) { [int]$CmbProfThreads.SelectedIndex } else { 0 }
    $pGroup = if ([string]::IsNullOrWhiteSpace($CmbProfGroup.Text)) { "Default" } else { $CmbProfGroup.Text.Trim() }
    $scInfo = Get-ProfileScheduleStatus $pName
    $pidVal = if ($existing) { $existing.Id } else { [Guid]::NewGuid().ToString() }

    $profileObj = [PSCustomObject]@{
        Id = $pidVal
        Name = $pName
        Group = $pGroup
        SyncMode = $syncMode
        ConflictPolicy = $conflictPol
        MaxDeletePercent = [int]$NumMaxDelete.Value
        EnginePreference = $engPref
        ProfileThreads = $pThreads
        BisyncInitialized = if ($ChkForceResync.Checked) { $false } elseif ($existing) { [bool]$existing.BisyncInitialized } else { $false }
        ScheduleSummary = $scInfo.Summary
        Status = if ($existing) { $existing.Status } else { "Ready" }
        Exclusions = ($excList -join "|")
        IncludedItems = $incItems
        SrcProvIdx = $CmbSrcProvider.SelectedIndex; SrcProvider = $Global:SrcProvider; SrcPath = $Global:SrcPath; SrcLocal = $Global:SrcLocalPath; SrcIsFile = $Global:SrcIsFile
        SrcProj = if ($Global:SrcProvider -in @("GCS","GDRIVE")) { if ($CmbSrcProjList.SelectedItem) { [string]$CmbSrcProjList.SelectedItem } else { [string]$CmbSrcProjList.Text.Trim() } } else { "" }; SrcBuc = if ($Global:SrcProvider -in @("GCS","GDRIVE")) { [string]$CmbSrcBucList.Text.Trim() } else { "" }; SrcDriveType = $CmbSrcProjList.SelectedIndex; SrcDriveId = if ($Global:SrcProvider -eq "GDRIVE" -and $CmbSrcProjList.SelectedIndex -eq 1 -and $Global:DriveMap.ContainsKey($CmbSrcBucList.Text.Trim())) { [string]$Global:DriveMap[$CmbSrcBucList.Text.Trim()] } elseif ($existing -and $existing.PSObject.Properties['SrcDriveId'] -and $existing.SrcBuc -eq $CmbSrcBucList.Text.Trim()) { [string]$existing.SrcDriveId } else { "" }
        DstProvIdx = $CmbDstProvider.SelectedIndex; DstProvider = $Global:DstProvider; DstPath = $Global:DstPath; DstLocal = $Global:DstLocalPath
        DstProj = if ($Global:DstProvider -in @("GCS","GDRIVE")) { if ($CmbDstProjList.SelectedItem) { [string]$CmbDstProjList.SelectedItem } else { [string]$CmbDstProjList.Text.Trim() } } else { "" }; DstBuc = if ($Global:DstProvider -in @("GCS","GDRIVE")) { [string]$CmbDstBucList.Text.Trim() } else { "" }; DstDriveType = $CmbDstProjList.SelectedIndex; DstDriveId = if ($Global:DstProvider -eq "GDRIVE" -and $CmbDstProjList.SelectedIndex -eq 1 -and $Global:DriveMap.ContainsKey($CmbDstBucList.Text.Trim())) { [string]$Global:DriveMap[$CmbDstBucList.Text.Trim()] } elseif ($existing -and $existing.PSObject.Properties['DstDriveId'] -and $existing.DstBuc -eq $CmbDstBucList.Text.Trim()) { [string]$existing.DstDriveId } else { "" }
        LogData = if ($existing) { $existing.LogData } else { "" }
        StartDate = if ($existing) { $existing.StartDate } else { "" }
        LastResumedDate = if ($existing) { $existing.LastResumedDate } else { "" }
        CompleteDate = if ($existing) { $existing.CompleteDate } else { "" }
        LogFilePath = if ($existing) { $existing.LogFilePath } else { "" }
        CsvLogPath = if ($existing) { $existing.CsvLogPath } else { "" }
        HtmlLogPath = if ($existing) { $existing.HtmlLogPath } else { "" }
        FailedListPath = if ($existing) { $existing.FailedListPath } else { "" }
        FailedCount = if ($existing) { [int]$existing.FailedCount } else { 0 }
        TotalSourceItems = if ($existing) { [long]$existing.TotalSourceItems } else { 0 }
        CumulativeCopied = if ($existing) { [long]$existing.CumulativeCopied } else { 0 }
        CumulativeBytes = if ($existing) { [long]$existing.CumulativeBytes } else { 0 }
        ResumeCount = if ($existing) { [int]$existing.ResumeCount } else { 0 }
        IncludeGlobalFilters = [bool]$ChkProfIncGlobal.Checked
        LastEngineUsed = if ($existing -and $existing.PSObject.Properties['LastEngineUsed']) { [string]$existing.LastEngineUsed } else { "" }
        CustomFilters = ($profFilters -join "|")
    }

    if ($existing) {
        for ($i = 0; $i -lt $Global:Tasks.Count; $i++) {
            if ($Global:Tasks[$i].Id -eq $pidVal) { $Global:Tasks[$i] = $profileObj; break }
        }
    } else {
        $Global:Tasks += $profileObj
    }
    $Global:SelectedProfileId = $pidVal
    Save-Tasks
    return $true
}

$BtnProfSave.Add_Click({ if (Save-ProfileFromEditor) { $Global:EditorSaveAndQueue = $false; $ProfileEditorForm.DialogResult = "OK"; $ProfileEditorForm.Close() } })
$BtnProfSaveQueue.Add_Click({ if (Save-ProfileFromEditor) { $Global:EditorSaveAndQueue = $true; $ProfileEditorForm.DialogResult = "OK"; $ProfileEditorForm.Close() } })
$BtnProfCancel.Add_Click({ $ProfileEditorForm.DialogResult = "Cancel"; $ProfileEditorForm.Close() })

$BtnProfFEdit.Add_Click({
    if ($LbxProfFilters.SelectedIndex -ge 0) {
        $cur = [string]$LbxProfFilters.SelectedItem
        $ed = [Microsoft.VisualBasic.Interaction]::InputBox("Edit exclusion pattern:", "Edit Per-Profile Filter", $cur)
        if (-not [string]::IsNullOrWhiteSpace($ed)) { $LbxProfFilters.Items[$LbxProfFilters.SelectedIndex] = $ed.Trim() }
    }
})
$LbxProfFilters.Add_DoubleClick({
    if ($LbxProfFilters.SelectedIndex -ge 0) {
        $cur = [string]$LbxProfFilters.SelectedItem
        $ed = [Microsoft.VisualBasic.Interaction]::InputBox("Edit exclusion pattern:", "Edit Per-Profile Filter", $cur)
        if (-not [string]::IsNullOrWhiteSpace($ed)) { $LbxProfFilters.Items[$LbxProfFilters.SelectedIndex] = $ed.Trim() }
    }
})
$BtnProfFGlobal.Add_Click({ Show-FilterDialog })
$BtnProfFAdd.Add_Click({
    $newF = [Microsoft.VisualBasic.Interaction]::InputBox("Enter exclusion glob pattern (e.g. *.tmp, \System Volume Information\):", "Add Exclusion Pattern", "")
    if (![string]::IsNullOrWhiteSpace($newF)) { [void]$LbxProfFilters.Items.Add($newF.Trim()) }
})
$LbxProfFilters.Add_DoubleClick({
    if ($LbxProfFilters.SelectedIndex -ge 0) {
        $edited = [Microsoft.VisualBasic.Interaction]::InputBox("Edit exclusion pattern:", "Edit Exclusion Pattern", $LbxProfFilters.SelectedItem)
        if (![string]::IsNullOrWhiteSpace($edited)) { $LbxProfFilters.Items[$LbxProfFilters.SelectedIndex] = $edited.Trim() }
    }
})
$BtnProfFRem.Add_Click({ if ($LbxProfFilters.SelectedIndex -ge 0) { $LbxProfFilters.Items.RemoveAt($LbxProfFilters.SelectedIndex) } })
$BtnProfFReset.Add_Click({
    $LbxProfFilters.Items.Clear()
    foreach ($df in $Global:DefaultFilters) { [void]$LbxProfFilters.Items.Add($df) }
})

$BtnSchedApply.Add_Click({
    $pName = $TxtProfName.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($pName)) { [System.Windows.Forms.MessageBox]::Show("Enter a Profile Name first under '1. General'.", "Profile Name Required") | Out-Null; return }
    $freq = [string]$CmbSchedFreq.SelectedItem
    $st = $TxtSchedTime.Text.Trim()
    if ($freq -in @("Hourly","Daily","Weekly") -and $st -notmatch '^\d{2}:\d{2}$') {
        [System.Windows.Forms.MessageBox]::Show("Enter Start Time in 24-hour HH:mm format (e.g. 02:00).", "Invalid Time") | Out-Null; return
    }
    $selDays = @()
    foreach ($d in @("MON","TUE","WED","THU","FRI","SAT","SUN")) { if ($DayCheckboxes[$d].Checked) { $selDays += $d } }
    $r = Set-ProfileSchedule $pName $freq $st $selDays
    $scInfo = Get-ProfileScheduleStatus $pName
    $LblSchedStatus.Text = "Current Task Scheduler Status: $($scInfo.Detail)"
    $icon = if ($r.Ok) { "Information" } else { "Warning" }
    [System.Windows.Forms.MessageBox]::Show($r.Message, "Task Scheduler", "OK", $icon) | Out-Null
})
$BtnSchedRemove.Add_Click({
    $pName = $TxtProfName.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($pName)) { return }
    $r = Remove-ProfileSchedule $pName
    $CmbSchedFreq.SelectedIndex = 0
    $LblSchedStatus.Text = "Current Task Scheduler Status: Not scheduled (Manual)"
    [System.Windows.Forms.MessageBox]::Show($r.Message, "Task Scheduler") | Out-Null
})

# --- LIVE QUEUE MANAGEMENT ---
function Add-ProfileToQueue([string]$profileId) {
    if ([string]::IsNullOrWhiteSpace($profileId)) { return }
    if ($Global:ActiveJobs.ContainsKey($profileId)) { return }
    if (-not $Global:TransferQueue.Contains($profileId)) {
        [void]$Global:TransferQueue.Add($profileId)
    }
    Sync-TasksToUI
    Start-NextQueuedProfileIfIdle
}

function Move-QueuedProfile([string]$profileId, [int]$delta) {
    $idx = $Global:TransferQueue.IndexOf($profileId)
    if ($idx -lt 0) { return }
    $newIdx = $idx + $delta
    if ($newIdx -lt 0 -or $newIdx -ge $Global:TransferQueue.Count) { return }
    $Global:TransferQueue.RemoveAt($idx)
    $Global:TransferQueue.Insert($newIdx, $profileId)
    Sync-TasksToUI
}

function Promote-QueuedProfileNext([string]$profileId) {
    $idx = $Global:TransferQueue.IndexOf($profileId)
    if ($idx -le 0) { return }
    $Global:TransferQueue.RemoveAt($idx)
    $Global:TransferQueue.Insert(0, $profileId)
    Sync-TasksToUI
}

function Remove-ProfileFromQueue([string]$profileId) {
    if ($Global:TransferQueue.Contains($profileId)) {
        [void]$Global:TransferQueue.Remove($profileId)
        Sync-TasksToUI
    }
}

function Open-ProfileArtifact([string]$kind) {
    $selId = Get-SelectedProfileId
    $p = Get-ProfileById $selId
    $job = if ($selId -and $Global:ActiveJobs.ContainsKey($selId)) { $Global:ActiveJobs[$selId] } else { $null }
    if ($kind -eq "HTML") {
        if ($job -and $job.HtmlLogPath) {
            if ($Global:IsGeneratingHtmlReport) { return }
            $Global:IsGeneratingHtmlReport = $true
            try {
                $job.EventStore.FlushStreams()
                $liveStatus = if ($job.IsPaused) { "Paused" } else { "Running" }
                $liveDur = if ($job.Stopwatch) { $job.Stopwatch.Elapsed.ToString("hh\:mm\:ss") } else { "00:00:00" }
                $liveCopied = [long]$p.CumulativeCopied + $job.Copied
                $liveBytes = [long]$p.CumulativeBytes + $job.EventStore.TotalBytesCopied
                $liveSkipped = [long]$job.Skipped
                if ($job.PSObject.Properties['StatsChecks'] -and [long]$job.StatsChecks -gt 0) {
                    $chkSkpLive = [math]::Max([long]0, ([long]$job.StatsChecks - [long]$job.Copied - [long]$job.Failed))
                    if ($chkSkpLive -gt $liveSkipped) { $liveSkipped = $chkSkpLive }
                }
                $liveTotItems = [math]::Max($job.TotalItems, ($liveCopied + $liveSkipped + $job.Failed))
                Write-HtmlAuditReport -HtmlPath $job.HtmlLogPath -CsvPath $job.CsvLogPath -TxtPath $job.LogPath -TaskName $p.Name -Status $liveStatus -EngineName $job.Plan.EngineLabel -SourceDesc (Format-ProfileEndpoint $p $true) -DestDesc (Format-ProfileEndpoint $p $false) -DurationStr $liveDur -AvgSpeed $job.LastSpeed -ExitCode 0 -ResumeCount $job.ResumeCount -TotalSourceItems $liveTotItems -CopiedCount $liveCopied -SkippedCount $liveSkipped -FailedCount $job.Failed -TotalBytesCopied $liveBytes -Store $job.EventStore -RunType $(if ($job.PSObject.Properties['RunType']) { $job.RunType } else { "Full Run" })
            } catch {
                if (-not [System.IO.File]::Exists($job.HtmlLogPath)) {
                    [System.Windows.Forms.MessageBox]::Show("Unable to generate HTML report: $($_.Exception.Message)`r`n`r`nFull CSV Event Log: $($job.CsvLogPath)", "HTML Report Error", "OK", "Warning") | Out-Null
                }
            } finally {
                $Global:IsGeneratingHtmlReport = $false
            }
            if ([System.IO.File]::Exists($job.HtmlLogPath)) { Start-Process $job.HtmlLogPath | Out-Null; return }
        }
        $hp = if ($p -and $p.HtmlLogPath -and [System.IO.File]::Exists($p.HtmlLogPath)) { $p.HtmlLogPath } else { $null }
        if ($hp) { Start-Process $hp | Out-Null; return }
        $kind = "TXT"
    }
    if ($kind -eq "CSV") {
        if ($job -and $job.EventStore) { try { $job.EventStore.FlushStreams() } catch {} }
        $cp = if ($job -and $job.CsvLogPath -and [System.IO.File]::Exists($job.CsvLogPath)) { $job.CsvLogPath } elseif ($p -and $p.CsvLogPath -and [System.IO.File]::Exists($p.CsvLogPath)) { $p.CsvLogPath } else { $null }
        if ($cp) { Start-Process $cp | Out-Null } else { [System.Windows.Forms.MessageBox]::Show("No CSV event log exists for this profile yet.", "CSV Not Found") | Out-Null }
        return
    }
    if ($job -and $job.EventStore) { try { $job.EventStore.FlushStreams() } catch {} }
    $tp = if ($job -and $job.LogPath -and [System.IO.File]::Exists($job.LogPath)) { $job.LogPath } elseif ($p -and $p.LogFilePath -and [System.IO.File]::Exists($p.LogFilePath)) { $p.LogFilePath } else { $null }
    if ($tp) { [System.Diagnostics.Process]::Start("notepad.exe", "`"$tp`"") | Out-Null }
    else { [System.Windows.Forms.MessageBox]::Show("No log file available for this profile yet.", "Log Empty") | Out-Null }
}

# --- MAIN WINDOW, MENU, TOOLBAR, CONTEXT MENU & TRAY EVENT HANDLERS ---
$Form.Add_Shown({
    Load-Tasks
    Sync-TasksToUI
    $SplitMainVertical.SplitterDistance = [math]::Floor($SplitMainVertical.Height * 0.52)
    if ($DgvProfiles.Rows.Count -gt 0) {
        Select-ProfileInBottomPane ([string]$DgvProfiles.Rows[0].Tag)
    }
})

$Form.Add_Resize({
    if ($Form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized -and $Global:AppSettings.MinimizeToTray -and -not $Global:IsShuttingDown) {
        $Form.ShowInTaskbar = $false
        $Form.Hide()
        try { $TrayIcon.ShowBalloonTip(2500, "Data Transfer Tool", "Running in the System Tray. Double-click the tray icon to restore.", [System.Windows.Forms.ToolTipIcon]::Info) } catch {}
    }
})

$restoreFromTray = {
    $Form.ShowInTaskbar = $true
    $Form.Show()
    $Form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
    $Form.Activate()
}
$TrayIcon.Add_DoubleClick($restoreFromTray)
$TrayShow.Add_Click($restoreFromTray)
$TrayPause.Add_Click({
    $targetId = $null
    foreach ($k in $Global:ActiveJobs.Keys) { $targetId = $k; break }
    if ($targetId) { Pause-Or-ResumeProfileJob $targetId }
})
$TrayExit.Add_Click({ $Global:IsShuttingDown = $true; $Form.Close() })

$CmbGroupFilter.Add_SelectedIndexChanged({ if (-not $Global:SyncingGrid) { Sync-TasksToUI } })
$TxtProfileSearch.Add_TextChanged({ if (-not $Global:SyncingGrid) { Sync-TasksToUI } })

$DgvProfiles.Add_SelectionChanged({
    if ($Global:SyncingGrid) { return }
    if ($DgvProfiles.SelectedRows.Count -gt 0) {
        Select-ProfileInBottomPane ([string]$DgvProfiles.SelectedRows[0].Tag)
    }
})
$DgvProfiles.Add_CellDoubleClick({
    $selId = Get-SelectedProfileId
    if ($selId -and -not $Global:ActiveJobs.ContainsKey($selId)) { Show-ProfileEditor $selId $false }
})

$CmbSrcSort.Add_SelectedIndexChanged({ if ($LbxSrcDir.Enabled) { Update-Directory $true } })
$CmbSort.Add_SelectedIndexChanged({ if ($LbxDstDir.Enabled) { Update-Directory $false } })
$BtnCheckAll.Add_Click({ for ($i=0; $i -lt $ChkExclusions.Items.Count; $i++) { $ChkExclusions.SetItemChecked($i, $true) } })
$BtnUncheckAll.Add_Click({ for ($i=0; $i -lt $ChkExclusions.Items.Count; $i++) { $ChkExclusions.SetItemChecked($i, $false) } })
$BtnDstRef.Add_Click({ Update-Directory $false })

$actNew = { Show-ProfileEditor "" $false }
$actModify = { $id = Get-SelectedProfileId; if ($id -and -not $Global:ActiveJobs.ContainsKey($id)) { Show-ProfileEditor $id $false } }
$actDuplicate = { $id = Get-SelectedProfileId; if ($id) { Show-ProfileEditor $id $true } }
$actDelete = {
    $id = Get-SelectedProfileId
    if (-not $id -or $Global:ActiveJobs.ContainsKey($id)) { return }
    $p = Get-ProfileById $id
    if ([System.Windows.Forms.MessageBox]::Show("Delete profile '$($p.Name)'?", "Confirm Delete", "YesNo", "Warning") -eq "Yes") {
        Remove-ProfileFromQueue $id
        [void](Remove-ProfileSchedule $p.Name)
        $Global:Tasks = @($Global:Tasks | Where-Object { $_.Id -ne $id })
        Save-Tasks; $Global:SelectedProfileId = $null; Sync-TasksToUI; Select-ProfileInBottomPane (Get-SelectedProfileId)
    }
}
$actClearAll = {
    if ($Global:ActiveJobs.Count -gt 0) { [System.Windows.Forms.MessageBox]::Show("Stop active/paused transfers before clearing all profiles.", "Active Jobs") | Out-Null; return }
    if ([System.Windows.Forms.MessageBox]::Show("Delete ALL saved profiles?", "Confirm Clear All", "YesNo", "Warning") -eq "Yes") {
        $Global:TransferQueue.Clear(); $Global:Tasks = @(); Save-Tasks; $Global:SelectedProfileId = $null; Sync-TasksToUI; Select-ProfileInBottomPane $null
    }
}
$actRun = { $id = Get-SelectedProfileId; if ($id) { Start-ProfileJob $id $false $false } }
$actSimRun = { $id = Get-SelectedProfileId; if ($id) { Show-SimulatedRunDialog $id } }
$actRetryFailed = { $id = Get-SelectedProfileId; if ($id) { Start-ProfileJob $id $true $false } }
$actPause = { $id = Get-SelectedProfileId; if ($id) { Pause-Or-ResumeProfileJob $id } }
$actStop = { $id = Get-SelectedProfileId; if ($id) { Stop-ProfileJob $id } }
$actQueueAdd = { $id = Get-SelectedProfileId; if ($id) { Add-ProfileToQueue $id } }
$actQueueUp = { $id = Get-SelectedProfileId; if ($id) { Move-QueuedProfile $id -1 } }
$actQueueDown = { $id = Get-SelectedProfileId; if ($id) { Move-QueuedProfile $id 1 } }
$actQueueNext = { $id = Get-SelectedProfileId; if ($id) { Promote-QueuedProfileNext $id } }
$actQueueRem = { $id = Get-SelectedProfileId; if ($id) { Remove-ProfileFromQueue $id } }
$actTheme = { $Global:AppSettings.IsDarkMode = -not $Global:AppSettings.IsDarkMode; Save-Settings; Update-Theme; Sync-TasksToUI }
$actSettings = { Show-SettingsDialog }
$actGuide = {
    $localGuide = Join-Path $Global:ScriptDir "USER_GUIDE.md"
    if (Test-Path -LiteralPath $localGuide) { Start-Process $localGuide } else { Start-Process "https://github.com/tonyyang-noaa/nwc-data-transfer-tool-repo/blob/main/USER_GUIDE.md" }
}

$MiNewProfile.Add_Click($actNew); $TbNew.Add_Click($actNew)
$MiModifyProfile.Add_Click($actModify); $TbModify.Add_Click($actModify); $CtxModify.Add_Click($actModify)
$MiDupProfile.Add_Click($actDuplicate); $CtxDuplicate.Add_Click($actDuplicate)
$MiDelProfile.Add_Click($actDelete); $TbDelete.Add_Click($actDelete); $CtxDelete.Add_Click($actDelete)
$MiClearAll.Add_Click($actClearAll)
$MiExit.Add_Click({ $Global:IsShuttingDown = $true; $Form.Close() })

$MiRun.Add_Click($actRun); $TbRun.Add_Click($actRun); $BtnRunNow.Add_Click($actRun); $CtxRun.Add_Click($actRun)
$MiSimRun.Add_Click($actSimRun); $TbSimRun.Add_Click($actSimRun); $BtnSimRun.Add_Click($actSimRun); $CtxSimRun.Add_Click($actSimRun)
$MiRetryFailed.Add_Click($actRetryFailed); $TbRetryFailed.Add_Click($actRetryFailed); $CtxRetryFailed.Add_Click($actRetryFailed)
$MiPause.Add_Click($actPause); $TbPause.Add_Click($actPause); $BtnPause.Add_Click($actPause); $CtxPause.Add_Click($actPause)
$MiStop.Add_Click($actStop); $TbStop.Add_Click($actStop); $BtnStop.Add_Click($actStop); $CtxStop.Add_Click($actStop)

$MiQueueAdd.Add_Click($actQueueAdd); $TbQueueAdd.Add_Click($actQueueAdd); $BtnQueueAdd.Add_Click($actQueueAdd); $CtxQueueAdd.Add_Click($actQueueAdd)
$BtnQueueUp.Add_Click($actQueueUp); $CtxQueueUp.Add_Click($actQueueUp)
$BtnQueueDown.Add_Click($actQueueDown); $CtxQueueDown.Add_Click($actQueueDown)
$BtnQueueNext.Add_Click($actQueueNext); $CtxQueueNext.Add_Click($actQueueNext)
$BtnQueueRemove.Add_Click($actQueueRem); $CtxQueueRemove.Add_Click($actQueueRem)

$MiOpenHtml.Add_Click({ Open-ProfileArtifact "HTML" }); $TbHtmlLog.Add_Click({ Open-ProfileArtifact "HTML" }); $BtnOpenLog.Add_Click({ Open-ProfileArtifact "HTML" }); $CtxHtml.Add_Click({ Open-ProfileArtifact "HTML" })
$MiOpenCsv.Add_Click({ Open-ProfileArtifact "CSV" }); $TbCsvLog.Add_Click({ Open-ProfileArtifact "CSV" }); $BtnOpenCsv.Add_Click({ Open-ProfileArtifact "CSV" }); $CtxCsv.Add_Click({ Open-ProfileArtifact "CSV" })
$MiOpenTxt.Add_Click({ Open-ProfileArtifact "TXT" }); $BtnOpenTxt.Add_Click({ Open-ProfileArtifact "TXT" }); $CtxTxt.Add_Click({ Open-ProfileArtifact "TXT" })
$MiToggleTheme.Add_Click($actTheme); $TbTheme.Add_Click($actTheme)
$MiGlobalSettings.Add_Click($actSettings); $TbSettings.Add_Click($actSettings); $BtnSettings.Add_Click($actSettings)
$MiGlobalFilters.Add_Click({ Show-FilterDialog })

$DgvProfiles.Add_CellMouseDown({
    param($s, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Right -and $e.RowIndex -ge 0 -and $e.RowIndex -lt $DgvProfiles.Rows.Count) {
        $DgvProfiles.ClearSelection()
        $DgvProfiles.Rows[$e.RowIndex].Selected = $true
    }
})

$CtxProfiles.Add_Opening({
    $CtxAssignGroup.DropDownItems.Clear()
    $selId = Get-SelectedProfileId
    $p = Get-ProfileById $selId
    $CtxAssignGroup.Enabled = ($null -ne $p)
    if (-not $p) { return }
    [void](Ensure-ProfileSchema $p)

    $groups = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    [void]$groups.Add("Default")
    foreach ($t in $Global:Tasks) {
        if ($t -and $t.PSObject.Properties['Group'] -and -not [string]::IsNullOrWhiteSpace($t.Group)) { [void]$groups.Add($t.Group.Trim()) }
    }
    foreach ($gName in ($groups | Sort-Object)) {
        $miG = New-Object System.Windows.Forms.ToolStripMenuItem($gName)
        $miG.Checked = ($p.Group -eq $gName)
        $miG.Tag = $gName
        $miG.Add_Click({
            param($sender, $e)
            $tid = Get-SelectedProfileId
            $tp = Get-ProfileById $tid
            if ($tp) {
                $tp.Group = [string]$sender.Tag
                Save-Tasks
                Sync-TasksToUI
            }
        })
        [void]$CtxAssignGroup.DropDownItems.Add($miG)
    }
    [void]$CtxAssignGroup.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    $miNewG = New-Object System.Windows.Forms.ToolStripMenuItem("+ New Group...")
    $miNewG.Add_Click({
        $tid = Get-SelectedProfileId
        $tp = Get-ProfileById $tid
        if (-not $tp) { return }
        $newGrp = [Microsoft.VisualBasic.Interaction]::InputBox("Enter a new Group name for profile '$($tp.Name)':", "Assign to New Group", "")
        if (-not [string]::IsNullOrWhiteSpace($newGrp)) {
            $tp.Group = $newGrp.Trim()
            Save-Tasks
            Sync-TasksToUI
        }
    })
    [void]$CtxAssignGroup.DropDownItems.Add($miNewG)
})
$MiMinTray.Add_Click({ $Form.WindowState = "Minimized"; $Form.Hide() })
$MiUserGuide.Add_Click($actGuide)

function Invoke-GlobalSignOut {
    param([string]$Provider)

    if ($Provider -eq "GCS") {
        if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount") {
            $confirm = [System.Windows.Forms.MessageBox]::Show("Clear active Google Cloud Service Account credentials?", "Clear Service Account", "YesNo", "Question")
            if ($confirm -eq "Yes") {
                Clear-GcsDiscoveryCaches
                Revoke-GcsServiceAccount
                [System.Windows.Forms.MessageBox]::Show("Service Account credentials cleared.", "Cleared") | Out-Null
            }
            return
        }
        if ($Global:AppSettings.ForceRcloneGcs) {
            $confirm = [System.Windows.Forms.MessageBox]::Show("Sign out of GCS OAuth (Rclone)? This will immediately remove the cached Rclone GCS token without affecting gcloud.", "Sign Out GCS (Rclone)", "YesNo", "Question")
            if ($confirm -eq "Yes") {
                $Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
                Stop-StaleRcloneAuth
                if ($Global:RcloneExe -and [System.IO.File]::Exists($Global:RcloneExe)) {
                    try {
                        $pInfo = New-Object System.Diagnostics.ProcessStartInfo
                        $pInfo.FileName = $Global:RcloneExe
                        $pInfo.Arguments = "config delete `"$Global:GcsBridgeName`" --config `"$Global:TempConfig`""
                        $pInfo.UseShellExecute = $false; $pInfo.CreateNoWindow = $true
                        $p = [System.Diagnostics.Process]::Start($pInfo)
                        [void]$p.WaitForExit(4000)
                    } catch {}
                }
                Remove-RcloneRemoteSection $Global:GcsBridgeName
                Clear-GcsDiscoveryCaches
                $Form.Cursor = [System.Windows.Forms.Cursors]::Default
                [System.Windows.Forms.MessageBox]::Show("Rclone GCS OAuth token cleared! Click Login/Auth to sign in with a different account.", "Signed Out (Rclone)") | Out-Null
            }
            return
        }

        $confirm = [System.Windows.Forms.MessageBox]::Show("Sign out of GCS OAuth (gcloud SDK)? This will clear your gcloud & ADC credentials without switching to Rclone.", "Sign Out GCS (gcloud)", "YesNo", "Warning")
        if ($confirm -eq "Yes") {
            $Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
            $gcmd = if ($Global:GCloudBin) { Join-Path $Global:GCloudBin "gcloud.cmd" } else { "gcloud.cmd" }
            try {
                $pInfo = New-Object System.Diagnostics.ProcessStartInfo
                $pInfo.FileName = "cmd.exe"; $pInfo.Arguments = "/c `"`"$gcmd`" auth revoke --all --quiet`""
                $pInfo.UseShellExecute = $false; $pInfo.CreateNoWindow = $true
                $p = [System.Diagnostics.Process]::Start($pInfo)
                [void]$p.WaitForExit(5000)
            } catch {}
            try {
                $pInfo = New-Object System.Diagnostics.ProcessStartInfo
                $pInfo.FileName = "cmd.exe"; $pInfo.Arguments = "/c `"`"$gcmd`" auth application-default revoke --quiet`""
                $pInfo.UseShellExecute = $false; $pInfo.CreateNoWindow = $true
                $p = [System.Diagnostics.Process]::Start($pInfo)
                [void]$p.WaitForExit(5000)
            } catch {}
            $adcPath = Join-Path $env:APPDATA "gcloud\application_default_credentials.json"
            if ([System.IO.File]::Exists($adcPath)) { try { [System.IO.File]::Delete($adcPath) } catch {} }
            try { Remove-Item Env:GOOGLE_APPLICATION_CREDENTIALS -ErrorAction SilentlyContinue } catch {}
            $gcloudAppData = Join-Path $env:APPDATA "gcloud"
            if (Test-Path -LiteralPath $gcloudAppData) {
                try { Remove-Item -Path "$gcloudAppData\credentials.db" -Force -ErrorAction SilentlyContinue } catch {}
                try { Remove-Item -Path "$gcloudAppData\access_tokens.db" -Force -ErrorAction SilentlyContinue } catch {}
                try { Remove-Item -Path "$gcloudAppData\legacy_credentials" -Recurse -Force -ErrorAction SilentlyContinue } catch {}
            }
            $Form.Cursor = [System.Windows.Forms.Cursors]::Default
            [System.Windows.Forms.MessageBox]::Show("gcloud SDK credentials cleared! Click Login/Auth to sign in again.", "Signed Out (gcloud)") | Out-Null
        }
    } elseif ($Provider -eq "GDRIVE") {
        $confirm = [System.Windows.Forms.MessageBox]::Show("Sign out of Google Drive? This will wipe your rclone auth token.", "Sign Out Google Drive", "YesNo", "Warning")
        if ($confirm -eq "Yes") {
            $Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
            Stop-StaleRcloneAuth
            if ($Global:RcloneExe -and (Test-Path -LiteralPath $Global:RcloneExe)) {
                try { 
                    $pInfo = New-Object System.Diagnostics.ProcessStartInfo
                    $pInfo.FileName = $Global:RcloneExe
                    $pInfo.Arguments = "config delete `"$Global:RemoteName`" --config `"$Global:TempConfig`""
                    $pInfo.UseShellExecute = $false
                    $pInfo.CreateNoWindow = $true
                    $p = [System.Diagnostics.Process]::Start($pInfo)
                    $p.WaitForExit(5000)
                } catch {}
            }
            
            Remove-RcloneRemoteSection $Global:RemoteName
            $Global:DriveMap.Clear()
            
            $Form.Cursor = [System.Windows.Forms.Cursors]::Default
            [System.Windows.Forms.MessageBox]::Show("Google Drive credentials successfully cleared! You can now click Login/Auth to sign in with a different account.", "Signed Out") | Out-Null
        }
    }
}

function Stop-StaleRcloneAuth {
    if ($Global:AuthProcess) {
        try {
            if (-not $Global:AuthProcess.HasExited) {
                Stop-Process -Id $Global:AuthProcess.Id -Force -ErrorAction SilentlyContinue
            }
        } catch {}
        $Global:AuthProcess = $null
    }

    $isPort53682Active = $false
    try {
        $listeners = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
        if ($listeners | Where-Object { $_.Port -eq 53682 }) {
            $isPort53682Active = $true
        }
    } catch {}

    if (-not $Global:IsTransferring) {
        Get-Process -Name "rclone" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    } elseif ($isPort53682Active) {
        try {
            $lines = & netstat.exe -ano -p tcp 2>$null
            foreach ($line in $lines) {
                if ($line -match ':53682\s+.*LISTENING\s+(\d+)') {
                    $portPid = [int]$matches[1]
                    if ($portPid -gt 0) {
                        Stop-Process -Id $portPid -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        } catch {}
    }
}

function Remove-RcloneRemoteSection([string]$SectionName) {
    if (-not [string]::IsNullOrWhiteSpace($SectionName) -and (Test-Path -LiteralPath $Global:TempConfig)) {
        try {
            $cfg = Get-Content -LiteralPath $Global:TempConfig -Raw -ErrorAction SilentlyContinue
            if ($cfg) {
                $pattern = "(?ms)\[$([regex]::Escape($SectionName))\].*?(?=\[[^\]]+\]|\z)"
                $newCfg = $cfg -replace $pattern, ''
                $newCfg = ($newCfg -replace '(\r?\n){3,}', "`r`n`r`n").Trim()
                if ($newCfg.Length -gt 0) { $newCfg += "`r`n" }
                [System.IO.File]::WriteAllText($Global:TempConfig, $newCfg, (New-Object System.Text.UTF8Encoding($false)))
            }
        } catch {}
    }
}

function Test-RcloneRemoteHasToken([string]$SectionName) {
    if ([string]::IsNullOrWhiteSpace($SectionName) -or -not (Test-Path -LiteralPath $Global:TempConfig)) {
        return $false
    }
    try {
        $cfg = Get-Content -LiteralPath $Global:TempConfig -Raw -ErrorAction SilentlyContinue
        if (-not $cfg) { return $false }
        $pattern = "(?ms)\[$([regex]::Escape($SectionName))\](?:(?!\[[^\]]+\]).)*?token\s*=\s*\{[^\r\n]+\}"
        return [bool]($cfg -match $pattern)
    } catch {
        return $false
    }
}

function Handle-SignOutClick([bool]$IsSrc) {
    $Prov = if($IsSrc){$Global:SrcProvider}else{$Global:DstProvider}
    if ($Prov -notmatch "GCS|GDRIVE") { return }

    Invoke-GlobalSignOut -Provider $Prov

    if ($IsSrc) { $Global:SrcPath = ""; $Global:SrcIsFile = $false } else { $Global:DstPath = "" }
    Handle-ProviderChange $IsSrc
}

$Global:SuppressAuthTypeChange = $false
function Get-GcsAuthDropdownIndex {
    if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount") { return 2 }
    if ($Global:AppSettings.ForceRcloneGcs) { return 1 }
    return 0
}
function Handle-AuthTypeChange([bool]$IsSrc) {
    if ($Global:SuppressAuthTypeChange) { return }
    $CmbAuth = if($IsSrc){$CmbSrcAuthType}else{$CmbDstAuthType}
    $OtherCmbAuth = if($IsSrc){$CmbDstAuthType}else{$CmbSrcAuthType}
    if ($CmbAuth.SelectedIndex -eq 0) {
        $Global:AppSettings.GcsAuthType = "UserOAuth"
        $Global:AppSettings.ForceRcloneGcs = $false
    } elseif ($CmbAuth.SelectedIndex -eq 1) {
        $Global:AppSettings.GcsAuthType = "UserOAuth"
        $Global:AppSettings.ForceRcloneGcs = $true
    } else {
        $Global:AppSettings.GcsAuthType = "ServiceAccount"
    }
    $Global:SuppressAuthTypeChange = $true
    try {
        if ($OtherCmbAuth.SelectedIndex -ne $CmbAuth.SelectedIndex) {
            $OtherCmbAuth.SelectedIndex = $CmbAuth.SelectedIndex
        }
    } finally {
        $Global:SuppressAuthTypeChange = $false
    }
    Save-Settings
    Set-RcloneEnvironment
    Set-GCloudEnvironment
    Handle-ProviderChange $IsSrc
    $otherIsSrc = -not $IsSrc
    $otherProv = if ($otherIsSrc) { $Global:SrcProvider } else { $Global:DstProvider }
    if ($otherProv -eq "GCS") { Handle-ProviderChange $otherIsSrc }
}
$CmbSrcAuthType.Add_SelectedIndexChanged({ Handle-AuthTypeChange $true })
$CmbDstAuthType.Add_SelectedIndexChanged({ Handle-AuthTypeChange $false })
$CmbProfEngine.Add_SelectedIndexChanged({
    if ($Global:LoadingHistory) { return }
    if ($CmbProfEngine.SelectedIndex -eq 1 -and $Global:AppSettings.GcsAuthType -ne "ServiceAccount" -and -not $Global:AppSettings.ForceRcloneGcs) {
        $Global:AppSettings.ForceRcloneGcs = $true
        Save-Settings
        Set-RcloneEnvironment
        $Global:SuppressAuthTypeChange = $true
        try {
            $CmbSrcAuthType.SelectedIndex = 1
            $CmbDstAuthType.SelectedIndex = 1
        } finally {
            $Global:SuppressAuthTypeChange = $false
        }
        if ($Global:SrcProvider -eq "GCS") { Handle-ProviderChange $true }
        if ($Global:DstProvider -eq "GCS") { Handle-ProviderChange $false }
    }
})

function Handle-AuthClick([bool]$IsSrc) {
    $Prov = if($IsSrc){$Global:SrcProvider}else{$Global:DstProvider}
    $ProvCmb = if($IsSrc){$CmbSrcProvider}else{$CmbDstProvider}
    $CmbProj = if($IsSrc){$CmbSrcProjList}else{$CmbDstProjList}
    $CmbBuc  = if($IsSrc){$CmbSrcBucList}else{$CmbDstBucList}
    $savedProj = if ($CmbProj.SelectedItem) { [string]$CmbProj.SelectedItem } else { $CmbProj.Text.Trim() }
    $savedBuc  = $CmbBuc.Text.Trim()
    $savedPath = if ($IsSrc) { $Global:SrcPath } else { $Global:DstPath }

    $restoreSelection = {
        $Global:LoadingHistory = $true
        try {
            if (-not [string]::IsNullOrWhiteSpace($savedProj) -and $savedProj -ne "Project" -and $savedProj -notmatch "^---") {
                if (-not $CmbProj.Items.Contains($savedProj)) { [void]$CmbProj.Items.Add($savedProj) }
                $CmbProj.SelectedItem = $savedProj
                $CmbProj.Enabled = $true
            }
            if (Test-ValidGcsBucketName $savedBuc) {
                if (-not $CmbBuc.Items.Contains($savedBuc)) { [void]$CmbBuc.Items.Add($savedBuc) }
                $CmbBuc.SelectedItem = $savedBuc
                $CmbBuc.Text = $savedBuc
                $CmbBuc.Enabled = $true
                $CmbBuc.Visible = $true
            }
            if ($IsSrc) { $Global:SrcPath = $savedPath } else { $Global:DstPath = $savedPath }
        } finally {
            $Global:LoadingHistory = $false
        }
    }
    
    if ($Prov -eq "GCS") {
        if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount") {
            $ofd = New-Object System.Windows.Forms.OpenFileDialog
            $ofd.Filter = "JSON Key Files (*.json)|*.json|All Files (*.*)|*.*"
            $ofd.Title = "Select Google Cloud Service Account JSON Key"
            if ($ofd.ShowDialog() -eq "OK") {
                $info = Get-GcsServiceAccountInfo $ofd.FileName
                if ($info) {
                    $activated = Activate-GcsServiceAccount $ofd.FileName
                    if ($activated) {
                        Handle-ProviderChange $IsSrc
                    } else {
                        [System.Windows.Forms.MessageBox]::Show("Failed to activate Google Cloud Service Account via gcloud.", "Activation Error", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
                    }
                } else {
                    [System.Windows.Forms.MessageBox]::Show("The selected file is not a valid Google Cloud Service Account JSON key.", "Invalid Key File", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                }
            }
            return
        }

        if ($Global:AppSettings.ForceRcloneGcs -and $Global:AppSettings.GcsAuthType -eq "UserOAuth") {
            if ([string]::IsNullOrWhiteSpace($Global:RcloneExe) -or -not (Test-Path -LiteralPath $Global:RcloneExe)) {
                Set-RcloneEnvironment
            }
            if ([string]::IsNullOrWhiteSpace($Global:RcloneExe) -or -not (Test-Path -LiteralPath $Global:RcloneExe)) {
                $Form.Cursor = [System.Windows.Forms.Cursors]::Default
                Log-Message "Rclone executable not found. Please configure Rclone.exe Path in Settings." "LightCoral"
                [System.Windows.Forms.MessageBox]::Show("Rclone.exe was not found. Please set the Rclone.exe path in Settings before authenticating.", "Rclone Not Found", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
                return
            }
            try {
                $Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
                try {
                    $pDel = New-Object System.Diagnostics.ProcessStartInfo
                    $pDel.FileName = $Global:RcloneExe
                    $pDel.Arguments = "config delete `"$Global:GcsBridgeName`" --config `"$Global:TempConfig`""
                    $pDel.UseShellExecute = $false; $pDel.CreateNoWindow = $true
                    $procDel = [System.Diagnostics.Process]::Start($pDel)
                    $procDel.WaitForExit(5000)
                } catch {}

                $authArgs = "config create `"$Global:GcsBridgeName`" `"google cloud storage`" env_auth=false bucket_policy_only=true directory_markers=true --config `"$Global:TempConfig`""
                $pInfo = New-Object System.Diagnostics.ProcessStartInfo
                $pInfo.FileName = $Global:RcloneExe
                $pInfo.Arguments = $authArgs
                $pInfo.UseShellExecute = $false; $pInfo.CreateNoWindow = $false
                $p = [System.Diagnostics.Process]::Start($pInfo)
                $p.WaitForExit()

                if ($p.ExitCode -eq 0) { $ProvCmb.SelectedIndex = 0; $ProvCmb.SelectedIndex = 1; & $restoreSelection }
            } catch {} finally {
                $Form.Cursor = [System.Windows.Forms.Cursors]::Default
            }
        } else {
            $gcmd = if ($Global:GCloudBin) { Join-Path $Global:GCloudBin "gcloud.cmd" } else { "gcloud.cmd" }
            try {
                $Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
                $pInfo = New-Object System.Diagnostics.ProcessStartInfo
                $pInfo.FileName = "cmd.exe"
                $pInfo.Arguments = "/c `"`"$gcmd`" auth login`""
                $pInfo.UseShellExecute = $false
                $pInfo.CreateNoWindow = $false
                $p = [System.Diagnostics.Process]::Start($pInfo)
                $p.WaitForExit()
                
                if ($p.ExitCode -eq 0) { 
                    $backupEnv = $env:GOOGLE_APPLICATION_CREDENTIALS
                    $env:GOOGLE_APPLICATION_CREDENTIALS = ""
                    $pInfo2 = New-Object System.Diagnostics.ProcessStartInfo
                    $pInfo2.FileName = "cmd.exe"
                    $pInfo2.Arguments = "/c `"`"$gcmd`" auth application-default login`""
                    $pInfo2.UseShellExecute = $false
                    $pInfo2.CreateNoWindow = $false
                    $p2 = [System.Diagnostics.Process]::Start($pInfo2)
                    $p2.WaitForExit()
                    
                    if ($backupEnv) { $env:GOOGLE_APPLICATION_CREDENTIALS = $backupEnv }
                    Set-GCloudEnvironment
                    $ProvCmb.SelectedIndex = 0; $ProvCmb.SelectedIndex = 1; & $restoreSelection
                }
            } catch {} finally {
                $Form.Cursor = [System.Windows.Forms.Cursors]::Default
            }
        }
    } else {
        if ([string]::IsNullOrWhiteSpace($Global:RcloneExe) -or -not (Test-Path -LiteralPath $Global:RcloneExe)) {
            Set-RcloneEnvironment
        }
        if ([string]::IsNullOrWhiteSpace($Global:RcloneExe) -or -not (Test-Path -LiteralPath $Global:RcloneExe)) {
            $Form.Cursor = [System.Windows.Forms.Cursors]::Default
            Log-Message "Rclone executable not found. Please configure Rclone.exe Path in Settings." "LightCoral"
            [System.Windows.Forms.MessageBox]::Show("Rclone.exe was not found. Please set the Rclone.exe path in Settings before authenticating.", "Rclone Not Found", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            return
        }

        $driveExtraArgs = ""
        if (-not [string]::IsNullOrWhiteSpace($Global:AppSettings.DriveClientId) -and -not [string]::IsNullOrWhiteSpace($Global:AppSettings.DriveClientSecret)) {
            $driveExtraArgs = " client_id=`"$($Global:AppSettings.DriveClientId)`" client_secret=`"$($Global:AppSettings.DriveClientSecret)`""
        }
        try {
            $Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor

            # 1. Stop any stale rclone auth process and free port 53682
            Stop-StaleRcloneAuth

            # 2. Delete existing remote and strip section from config
            try {
                $pDel = New-Object System.Diagnostics.ProcessStartInfo
                $pDel.FileName = $Global:RcloneExe
                $pDel.Arguments = "config delete `"$Global:RemoteName`" --config `"$Global:TempConfig`""
                $pDel.UseShellExecute = $false
                $pDel.CreateNoWindow = $true
                $proc = [System.Diagnostics.Process]::Start($pDel)
                $proc.WaitForExit(5000)
            } catch {}
            Remove-RcloneRemoteSection $Global:RemoteName
            $Global:DriveMap.Clear()

            # 3. Log OAuth start
            Log-Message "Starting Google Drive OAuth login in browser (http://127.0.0.1:53682/)..."

            # 4. Start rclone config create and pump events with 180s timeout
            $authArgs = "config create `"$Global:RemoteName`" drive scope=drive team_drive=`"`"$driveExtraArgs --config `"$Global:TempConfig`""
            $pInfo = New-Object System.Diagnostics.ProcessStartInfo
            $pInfo.FileName = $Global:RcloneExe
            $pInfo.Arguments = $authArgs
            $pInfo.UseShellExecute = $false
            $pInfo.CreateNoWindow = $false
            $p = [System.Diagnostics.Process]::Start($pInfo)
            $Global:AuthProcess = $p

            $authSw = [System.Diagnostics.Stopwatch]::StartNew()
            while (-not $p.HasExited -and $authSw.Elapsed.TotalSeconds -lt 180) {
                [System.Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 150
            }

            if (-not $p.HasExited) {
                Stop-StaleRcloneAuth
                Remove-RcloneRemoteSection $Global:RemoteName
            $Global:DriveMap.Clear()
                Log-Message "Google Drive authentication timed out after 180 seconds." "LightCoral"
                [System.Windows.Forms.MessageBox]::Show("Google Drive authentication timed out after 180 seconds. Please try again.", "Authentication Timeout", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            } elseif ($p.ExitCode -eq 0 -and (Test-RcloneRemoteHasToken $Global:RemoteName)) {
                Log-Message "Google Drive authentication succeeded." "LightGreen"
                $ProvCmb.SelectedIndex = 0; $ProvCmb.SelectedIndex = 2
            } else {
                Remove-RcloneRemoteSection $Global:RemoteName
            $Global:DriveMap.Clear()
                Log-Message "Google Drive authentication failed or was cancelled (ExitCode: $($p.ExitCode))." "LightCoral"
                [System.Windows.Forms.MessageBox]::Show("Google Drive authentication failed or was cancelled (ExitCode: $($p.ExitCode)).", "Authentication Failed", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
            }
        } catch {
            Log-Message "Google Drive authentication error: $($_.Exception.Message)" "LightCoral"
        } finally {
            $Global:AuthProcess = $null
            $Form.Cursor = [System.Windows.Forms.Cursors]::Default
        }
    }
}
$BtnSrcAuth.Add_Click({ Handle-AuthClick $true })
$BtnDstAuth.Add_Click({ Handle-AuthClick $false })

$BtnSrcSignOut.Add_Click({ Handle-SignOutClick $true })
$BtnDstSignOut.Add_Click({ Handle-SignOutClick $false })

function Handle-ProviderChange([bool]$IsSrc) {
    $ProvCmb = if($IsSrc){$CmbSrcProvider}else{$CmbDstProvider}; $ProvList = @("", "GCS", "GDRIVE", "LOCAL"); $Prov = $ProvList[$ProvCmb.SelectedIndex]
    if($IsSrc){$Global:SrcProvider=$Prov; $Global:SrcPath=""; $Global:SrcIsFile=$false}else{$Global:DstProvider=$Prov; $Global:DstPath=""}
    
    $CmbAuth = if($IsSrc){$CmbSrcAuthType}else{$CmbDstAuthType}
    $BtnAuth = if($IsSrc){$BtnSrcAuth}else{$BtnDstAuth}; $LblStat = if($IsSrc){$LblSrcAuthStatus}else{$LblDstAuthStatus}
    $BtnSignOut = if($IsSrc){$BtnSrcSignOut}else{$BtnDstSignOut}
    $CmbProj = if($IsSrc){$CmbSrcProjList}else{$CmbDstProjList}; $CmbBuc = if($IsSrc){$CmbSrcBucList}else{$CmbDstBucList}
    $BtnLoc = if($IsSrc){$BtnSrcLoc}else{$BtnDstLoc}; $Lbx = if($IsSrc){$LbxSrcDir}else{$LbxDstDir}
    
    $Lbx.Items.Clear(); $Lbx.Enabled = $false; $BtnUpload.Enabled = $false
    
    $CmbAuth.Visible = ($Prov -eq "GCS")
    if ($Prov -eq "GCS") {
        $Global:SuppressAuthTypeChange = $true
        try { $CmbAuth.SelectedIndex = (Get-GcsAuthDropdownIndex) } finally { $Global:SuppressAuthTypeChange = $false }
        $BtnAuth.Location = New-Object System.Drawing.Point(182, 64)
        $BtnAuth.Size = New-Object System.Drawing.Size(85, 25)
        $BtnSignOut.Location = New-Object System.Drawing.Point(182, 64)
        $BtnSignOut.Size = New-Object System.Drawing.Size(85, 25)
        $LblStat.Location = New-Object System.Drawing.Point(272, 68)
        $BtnAuth.Text = if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount") { "Select Key" } else { "Login/Auth" }
        $BtnSignOut.Text = if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount") { "Clear Key" } else { "Sign Out" }
    } else {
        $BtnAuth.Location = New-Object System.Drawing.Point(5, 64)
        $BtnAuth.Size = New-Object System.Drawing.Size(95, 25)
        $BtnSignOut.Location = New-Object System.Drawing.Point(105, 64)
        $BtnSignOut.Size = New-Object System.Drawing.Size(85, 25)
        $LblStat.Location = New-Object System.Drawing.Point(195, 68)
        $BtnAuth.Text = "Login/Auth"
        $BtnSignOut.Text = "Sign Out"
    }

    $CmbProj.Visible=($Prov -eq "GCS" -or $Prov -eq "GDRIVE"); 
    $CmbBuc.Visible=($Prov -eq "GCS") 
    $BtnLoc.Visible=($Prov -eq "LOCAL")
    
    $BtnSignOut.Visible = ($Prov -match "GCS|GDRIVE")
    $BtnSignOut.Enabled = $false
    
    if ($IsSrc) { 
        $BtnSrcFilter.Visible = ($Prov -eq "LOCAL") 
    }

    if ($Prov -eq "GCS") { 
        $CmbProj.DropDownStyle = "DropDown"
        $CmbProj.Items.Clear(); [void]$CmbProj.Items.Add("Project"); $CmbProj.SelectedIndex=0; $CmbProj.Enabled=$false 
    } elseif ($Prov -eq "GDRIVE") { 
        $CmbProj.DropDownStyle = "DropDownList"
        $CmbProj.Items.Clear(); [void]$CmbProj.Items.Add("My Drive"); [void]$CmbProj.Items.Add("Shared Drive")
        $Global:SuppressProjChange = $true
        try { $CmbProj.SelectedIndex = 0 } finally { $Global:SuppressProjChange = $false }
        $CmbProj.Enabled=$false
    }

    if ($Prov -eq "") { 
        $LblStat.Text = "Not Connected"; $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightCoral" } else { "Red" }; $BtnAuth.Enabled = $false; 
        return 
    } 

    if ($Global:LoadingHistory) {
        if ($Prov -eq "GCS") { 
            $LblStat.Text = if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount") { "Auth (SA)" } else { "Auth (GCS)" }
            $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightGreen" } else { "Green" }
            $BtnSignOut.Enabled = $true
            $BtnAuth.Enabled = $false 
        }
        elseif ($Prov -eq "GDRIVE") { $LblStat.Text = Get-DriveAuthLabel; $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightGreen" } else { "Green" }; $BtnSignOut.Enabled = $true; $BtnAuth.Enabled = $false }
        elseif ($Prov -eq "LOCAL") { $LblStat.Text = "Local Active"; $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightGreen" } else { "Green" } }
        $Lbx.Enabled = $true
        return
    }

    if ($Prov -eq "LOCAL") {
        $BtnAuth.Enabled = $false; $LblStat.Text = "Local Active"; $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightGreen" } else { "Green" }
        $Lbx.Enabled = $true; 
        if (-not $IsSrc -and -not $Global:LoadingHistory) { $BtnDstNewF.Enabled = $true; $BtnDstRef.Enabled = $true } 
        if (($IsSrc -and $Global:SrcLocalPath) -or (!$IsSrc -and $Global:DstLocalPath)) { Update-Directory $IsSrc }
    } else {
        $BtnAuth.Enabled = $false; $LblStat.Text = "Checking..."; $LblStat.ForeColor = "Orange"; [System.Windows.Forms.Application]::DoEvents()
        if ($Prov -eq "GCS") {
            if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount") {
                $saKey = $Global:AppSettings.GcsServiceAccountKeyPath
                $saInfo = Get-GcsServiceAccountInfo $saKey
                if ($saInfo -and (Test-Path -LiteralPath $saKey)) {
                    $shortEmail = if ($saInfo.client_email.Length -gt 18) { $saInfo.client_email.Substring(0, 15) + "..." } else { $saInfo.client_email }
                    $LblStat.Text = "Auth (SA: $shortEmail)"; $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightGreen" } else { "Green" }
                    $BtnSignOut.Visible = $true
                    $BtnSignOut.Enabled = $true
                    $BtnAuth.Visible = $false
                    $CmbProj.Items.Clear()
                    if ($saInfo.project_id) {
                        [void]$CmbProj.Items.Add($saInfo.project_id)
                    } else {
                        [void]$CmbProj.Items.Add("[ No Project ID (Manual) ]")
                    }
                    $CmbProj.Enabled = $true; $CmbProj.SelectedIndex = 0
                    if (-not $IsSrc -and -not $Global:LoadingHistory) { $BtnDstRef.Enabled = $true }
                } else {
                    $LblStat.Text = "Key Required"; $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightCoral" } else { "Red" }
                    $BtnSignOut.Visible = $false
                    $BtnAuth.Visible = $true
                    $BtnAuth.Enabled = $true
                    $CmbProj.Items.Clear(); [void]$CmbProj.Items.Add("[ No Project ID (Manual) ]")
                    $CmbProj.Enabled = $true; $CmbProj.SelectedIndex = 0
                }
            } else {
            if ($Global:AppSettings.ForceRcloneGcs) {
                $cfgData = Get-Content -LiteralPath $Global:TempConfig -Raw -ErrorAction SilentlyContinue
                if ($cfgData -and $cfgData -match "(?ms)\[$([regex]::Escape($Global:GcsBridgeName))\].*?token\s*=") {
                    $LblStat.Text = "Auth (Rclone OAuth)"; $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightGreen" } else { "Green" }
                    $BtnAuth.Visible = $false; $BtnAuth.Enabled = $false
                    $BtnSignOut.Visible = $true; $BtnSignOut.Enabled = $true; $BtnSignOut.BringToFront()
                    $CmbProj.Items.Clear(); [void]$CmbProj.Items.Add("--- Project ---"); [void]$CmbProj.Items.Add("[ No Project ID (Manual) ]")
                    try {
                        foreach ($pidItem in (Get-GcsProjectsFast)) { [void]$CmbProj.Items.Add($pidItem) }
                    } catch {}
                    $CmbProj.Enabled = $true; $CmbProj.SelectedIndex = 0
                    if (-not $IsSrc -and -not $Global:LoadingHistory) { $BtnDstRef.Enabled = $true }
                } else {
                    $LblStat.Text = "Not Connected"; $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightCoral" } else { "Red" }
                    $BtnSignOut.Visible = $false; $BtnSignOut.Enabled = $false
                    $BtnAuth.Visible = $true; $BtnAuth.Enabled = $true; $BtnAuth.BringToFront()
                    $CmbProj.Items.Clear(); [void]$CmbProj.Items.Add("[ No Project ID (Manual) ]")
                    $CmbProj.Enabled = $true; $CmbProj.SelectedIndex = 0
                }
            } else {
                $projListFast = @()
                try { $projListFast = @(Get-GcsProjectsFast) } catch { $projListFast = @() }
                if ($projListFast.Count -gt 0 -or (Test-TransferAuthValid "GCS")) {
                    $LblStat.Text = "Auth (gcloud)"; $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightGreen" } else { "Green" }
                    $BtnAuth.Visible = $false; $BtnAuth.Enabled = $false
                    $BtnSignOut.Visible = $true; $BtnSignOut.Enabled = $true; $BtnSignOut.BringToFront()
                    $CmbProj.Items.Clear(); [void]$CmbProj.Items.Add("--- Project ---"); [void]$CmbProj.Items.Add("[ No Project ID (Manual) ]")
                    foreach ($pidItem in $projListFast) { [void]$CmbProj.Items.Add($pidItem) }
                    $CmbProj.Enabled = $true; $CmbProj.SelectedIndex = 0
                    if (-not $IsSrc -and -not $Global:LoadingHistory) { $BtnDstRef.Enabled = $true }
                } else {
                    $LblStat.Text = "Not Connected"; $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightCoral" } else { "Red" }
                    $BtnSignOut.Visible = $false; $BtnSignOut.Enabled = $false
                    $BtnAuth.Visible = $true; $BtnAuth.Enabled = $true; $BtnAuth.BringToFront()
                    $CmbProj.Items.Clear(); [void]$CmbProj.Items.Add("[ No Project ID (Manual) ]")
                    $CmbProj.Enabled = $true; $CmbProj.SelectedIndex = 0
                }
            }
        }
        } elseif ($Prov -eq "GDRIVE") {
            $hasGDriveToken = Test-RcloneRemoteHasToken $Global:RemoteName
            $isGDriveValid = if ($hasGDriveToken) { Test-TransferAuthValid "GDRIVE" } else { $false }
            if (-not $hasGDriveToken -or -not $isGDriveValid) {
                $Global:DriveMap.Clear()
                $LblStat.Text = if ($hasGDriveToken) { "Token Expired" } else { "Not Connected" }
                $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightCoral" } else { "Red" }
                $BtnAuth.Visible = $true; $BtnAuth.Enabled = $true; $BtnAuth.BringToFront()
                $BtnSignOut.Visible = $hasGDriveToken; $BtnSignOut.Enabled = $hasGDriveToken
                $CmbProj.Enabled = $false
                $CmbBuc.Visible = $false; $CmbBuc.Enabled = $false
                $Lbx.Enabled = $false
                $LblP = if ($IsSrc) { $LblSrcPath } else { $LblDstPath }
                $LblP.Text = if ($hasGDriveToken) { "Path: / (Google Drive token expired - click Login/Auth)" } else { "Path: / (Click Login/Auth to connect Google Drive)" }
            } else {
                $LblStat.Text = Get-DriveAuthLabel
                $LblStat.ForeColor = if ($Global:AppSettings.IsDarkMode) { "LightGreen" } else { "Green" }
                $BtnAuth.Visible = $true; $BtnAuth.Enabled = $false
                $BtnSignOut.Visible = $true; $BtnSignOut.Enabled = $true; $BtnSignOut.BringToFront()
                $CmbProj.Enabled = $true
                $Lbx.Enabled = $true
                if (-not $IsSrc -and -not $Global:LoadingHistory) {
                    $BtnDstNewF.Enabled = $true
                    $BtnDstRef.Enabled = $true
                }
                Update-Directory $IsSrc
            }
        }
    }
}
$CmbSrcProvider.Add_SelectedIndexChanged({ Handle-ProviderChange $true })
$CmbDstProvider.Add_SelectedIndexChanged({ Handle-ProviderChange $false })

function Handle-ProjChange([bool]$IsSrc) {
    if ($Global:LoadingHistory -or $Global:SuppressProjChange) { return }
    $Prov = if($IsSrc){$Global:SrcProvider}else{$Global:DstProvider}
    $CmbProj = if($IsSrc){$CmbSrcProjList}else{$CmbDstProjList}; $CmbBuc = if($IsSrc){$CmbSrcBucList}else{$CmbDstBucList}
    
    if($Prov -eq "GCS") {
        $CmbBuc.DropDownStyle = "DropDown"
        $selectedProj = if ($CmbProj.SelectedItem) { [string]$CmbProj.SelectedItem } else { $CmbProj.Text.Trim() }
        
        if ($selectedProj -eq "[ No Project ID (Manual) ]") {
            $CmbBuc.Items.Clear()
            $CmbBuc.Text = "Type Bucket & Press Enter..."
            $CmbBuc.Enabled = $true
            $CmbBuc.Visible = $true
        } elseif ([string]::IsNullOrWhiteSpace($selectedProj) -or $selectedProj -eq "Project" -or $selectedProj -match "^---") {
            $CmbBuc.Items.Clear()
            $CmbBuc.Text = ""
            $CmbBuc.Enabled = $false
        } else {
            $CmbBuc.Items.Clear()
            $CmbBuc.Text = "Loading buckets..."
            $CmbBuc.Enabled = $false
            $CmbBuc.Visible = $true
            $Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
            [System.Windows.Forms.Application]::DoEvents()
            
            $projArg = Get-GcsProjectArg $selectedProj
            $discoveredBuckets = [System.Collections.Generic.List[string]]::new()
            $bucketListErr = ""

            # Tier 0: Fast GCS JSON API bucket listing (with session cache; works for both Rclone OAuth & gcloud SDK)
            try {
                foreach ($fb in (Get-GcsBucketsFast $selectedProj)) {
                    if (-not $discoveredBuckets.Contains($fb)) { $discoveredBuckets.Add($fb) }
                }
            } catch {}

            # Tier 1: gcloud storage buckets list --format=json (only if REST API returned none & not ForceRcloneGcs)
            if ($discoveredBuckets.Count -eq 0 -and -not $Global:AppSettings.ForceRcloneGcs) {
                try {
                    $bucketsJson = Execute-Cli-Json -cmdArgs (("storage buckets list {0} --format=json" -f $projArg).Trim()) -isRclone $false
                    if ($bucketsJson) {
                        $bArray = if ($bucketsJson -is [array]) { $bucketsJson } else { @($bucketsJson) }
                        foreach ($b in $bArray) {
                            $bName = if ($b.name) { [string]$b.name } elseif ($b.id) { [string]$b.id } else { $null }
                            if (-not [string]::IsNullOrWhiteSpace($bName)) {
                                $bClean = $bName.Trim() -replace '^gs://', '' -replace '/$', ''
                                if ((Test-ValidGcsBucketName $bClean) -and -not $discoveredBuckets.Contains($bClean)) {
                                    $discoveredBuckets.Add($bClean)
                                }
                            }
                        }
                    }
                } catch {}
            }

            # Tier 2: gcloud storage buckets list --format="value(name)" (StdOut only, ExitCode == 0)
            if ($discoveredBuckets.Count -eq 0 -and -not $Global:AppSettings.ForceRcloneGcs) {
                try {
                    $t2Res = Execute-Cli-Result -cmdArgs (("storage buckets list {0} --format=`"value(name)`"" -f $projArg).Trim()) -isRclone $false
                    if ($t2Res.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($t2Res.StdOut)) {
                        foreach ($line in ($t2Res.StdOut -split "`r?`n")) {
                            $bClean = $line.Trim() -replace '^gs://', '' -replace '/$', ''
                            if ((Test-ValidGcsBucketName $bClean) -and -not $discoveredBuckets.Contains($bClean)) {
                                $discoveredBuckets.Add($bClean)
                            }
                        }
                    } elseif (-not [string]::IsNullOrWhiteSpace($t2Res.StdErr)) {
                        $bucketListErr = ($t2Res.StdErr -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1)
                    }
                } catch {}
            }

            # Tier 3: Legacy gsutil ls -p <project> fallback (StdOut only, ExitCode == 0)
            if ($discoveredBuckets.Count -eq 0 -and -not $Global:AppSettings.ForceRcloneGcs) {
                try {
                    $gsBuckets = Execute-Gsutil-Result -cmdArgs "ls -p `"$selectedProj`""
                    if ($gsBuckets.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($gsBuckets.StdOut)) {
                        foreach ($line in ($gsBuckets.StdOut -split "`r?`n")) {
                            $bClean = $line.Trim() -replace '^gs://', '' -replace '/$', ''
                            if ((Test-ValidGcsBucketName $bClean) -and -not $discoveredBuckets.Contains($bClean)) {
                                $discoveredBuckets.Add($bClean)
                            }
                        }
                    }
                } catch {}
            }
            if ($discoveredBuckets.Count -gt 0 -and -not $Global:GcsBucketCache.ContainsKey($selectedProj)) {
                $Global:GcsBucketCache[$selectedProj] = @($discoveredBuckets)
            }
            
            $Form.Cursor = [System.Windows.Forms.Cursors]::Default
            $CmbBuc.Items.Clear()
            
            if ($discoveredBuckets.Count -gt 0) {
                [void]$CmbBuc.Items.Add("--- Select Bucket ---")
                foreach ($b in $discoveredBuckets) {
                    [void]$CmbBuc.Items.Add($b)
                }
                $CmbBuc.Enabled = $true
                $CmbBuc.SelectedIndex = 0
            } else {
                # Fallback to manual entry if no buckets found or permission denied (403)
                if ($Global:AppSettings.IsDebugMode -and -not [string]::IsNullOrWhiteSpace($bucketListErr)) {
                    Log-Message "DEBUG: GCS bucket discovery for '$selectedProj' could not list buckets ($($bucketListErr.Trim()))." "DarkGray"
                }
                $CmbBuc.Text = "Type Bucket & Press Enter..."
                $CmbBuc.Enabled = $true
            }
        }
    } elseif ($Prov -eq "GDRIVE") {
        $CmbBuc.DropDownStyle = "DropDownList"
        if($IsSrc){$Global:SrcPath=""}else{$Global:DstPath=""}
        $Lbx = if($IsSrc){$LbxSrcDir}else{$LbxDstDir}
        $LblP = if($IsSrc){$LblSrcPath}else{$LblDstPath}

        if($CmbProj.SelectedItem -eq "Shared Drive"){
            $Lbx.Items.Clear()
            if ($IsSrc) { $ChkExclusions.Items.Clear() }
            $Lbx.Enabled = $false

            if ($Global:DriveMap.Count -eq 0) {
                $LblP.Text = "Path: / (Loading Shared Drives...)"
                $Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
                try {
                    $d = Execute-Cli-Json -cmdArgs "backend drives `"${Global:RemoteName}:`" --config `"$Global:TempConfig`" --contimeout 15s --timeout 30s --json" -isRclone $true
                    if ($d) {
                        $dArray = if ($d -is [array]) { $d } else { @($d) }
                        foreach ($i in $dArray) {
                            if ($i.name -and $i.id) { $Global:DriveMap[$i.name] = $i.id }
                        }
                    }
                } catch {} finally {
                    $Form.Cursor = [System.Windows.Forms.Cursors]::Default
                }
            }

            $CmbBuc.BeginUpdate()
            try {
                $CmbBuc.Items.Clear()
                if ($Global:DriveMap.Count -gt 0) {
                    [void]$CmbBuc.Items.Add("--- Select Shared Drive ---")
                    foreach ($dName in ($Global:DriveMap.Keys | Sort-Object)) {
                        [void]$CmbBuc.Items.Add($dName)
                    }
                    $CmbBuc.Enabled = $true; $CmbBuc.Visible = $true
                    if ($Global:DriveMap.Count -eq 1) {
                        $CmbBuc.SelectedIndex = 1
                    } else {
                        $CmbBuc.SelectedIndex = 0
                        $LblP.Text = "Path: / (Select a Shared Drive)"
                    }
                } else {
                    [void]$CmbBuc.Items.Add("[ No Shared Drives Found ]")
                    $CmbBuc.Enabled = $false; $CmbBuc.Visible = $true
                    $CmbBuc.SelectedIndex = 0
                    $LblP.Text = "Path: / (No Shared Drives Found)"
                }
            } finally {
                $CmbBuc.EndUpdate()
            }
        } else { 
            $CmbBuc.Items.Clear()
            $CmbBuc.Text = ""
            $CmbBuc.Enabled = $false
            $CmbBuc.Visible = $false
            $Lbx.Enabled = $true
            if (-not $IsSrc -and -not $Global:LoadingHistory) {
                $BtnDstNewF.Enabled = $true
                $BtnDstRef.Enabled = $true
            }
            Update-Directory $IsSrc 
        }
    }
}
$CmbSrcProjList.Add_SelectedIndexChanged({ Handle-ProjChange $true }); $CmbDstProjList.Add_SelectedIndexChanged({ Handle-ProjChange $false })
$CmbSrcBucList.Add_SelectedIndexChanged({ if($Global:LoadingHistory){return}; if($CmbSrcBucList.SelectedIndex -gt 0 -or $CmbSrcBucList.Items.Count -eq 0){ $LbxSrcDir.Enabled=$true; $Global:SrcPath=""; Update-Directory $true } })
$CmbDstBucList.Add_SelectedIndexChanged({ 
    if($Global:LoadingHistory){return}; 
    if($CmbDstBucList.SelectedIndex -gt 0 -or $CmbDstBucList.Items.Count -eq 0){ 
        $LbxDstDir.Enabled=$true; $BtnDstNewF.Enabled=$true; 
        $BtnDstRef.Enabled=$true; 
        $Global:DstPath=""; Update-Directory $false 
    } 
})

function Handle-LbxDClick([bool]$IsSrc) {
    if ($Global:IsTransferring) { return }
    $Lbx = if($IsSrc){$LbxSrcDir}else{$LbxDstDir}; $sel = $Lbx.SelectedItem; if (!$sel) { return }
    $Prov = if($IsSrc){$Global:SrcProvider}else{$Global:DstProvider}
    $LocP = if($IsSrc){$Global:SrcLocalPath}else{$Global:DstLocalPath}
    $CPath = if($IsSrc){$Global:SrcPath}else{$Global:DstPath}

    $selType = $null
    $selName = $null
    if ($sel.PSObject -and $sel.PSObject.Properties["Type"] -and $sel.PSObject.Properties["Name"]) {
        $selType = [int]$sel.Type
        $selName = [string]$sel.Name
    }

    if ($selType -eq -1 -or $sel -match "^\.\.\s\[Go\sUp\]") {
        if ($Prov -eq "LOCAL") { 
            $parent = Split-Path $LocP
            if (-not [string]::IsNullOrEmpty($parent)) { $LocP = $parent } 
        } else { 
            $parts = $CPath.TrimEnd('/') -split '/'
            $CPath = if ($parts.Count -le 1) {""} else {($parts[0..($parts.Count-2)] -join '/') + "/"} 
        }
        if ($IsSrc -and $Global:SrcIsFile) { $Global:SrcIsFile = $false }
    } elseif ($selType -eq 0) {
        if ($Prov -eq "LOCAL") { $LocP = Join-Path $LocP $selName.TrimEnd('/') } else { $CPath += $selName }
    } elseif ($selType -eq 1) {
        if ($IsSrc) { $Global:SrcIsFile = $true; if ($Prov -eq "LOCAL") { $LocP = Join-Path $LocP $selName } else { $CPath += $selName } } else { return }
    } elseif ($sel -match '^\[DIR\]\s+(.*?)\s+\|') { 
        if ($Prov -eq "LOCAL") { $LocP = Join-Path $LocP $Matches[1].Trim().TrimEnd('/') } else { $CPath += $Matches[1].Trim() }
    } elseif ($sel -match '^\[FILE\]\s+(.*?)\s+\|') {
        if ($IsSrc) { $Global:SrcIsFile = $true; if ($Prov -eq "LOCAL") { $LocP = Join-Path $LocP $Matches[1].Trim() } else { $CPath += $Matches[1].Trim() } } else { return }
    } else { return }
    
    if($IsSrc){$Global:SrcLocalPath=$LocP; $Global:SrcPath=$CPath}else{$Global:DstLocalPath=$LocP; $Global:DstPath=$CPath}
    Update-Directory $IsSrc
}
$LbxSrcDir.Add_DoubleClick({ Handle-LbxDClick $true }); $LbxDstDir.Add_DoubleClick({ Handle-LbxDClick $false })

$BtnSrcLoc.Add_Click({ $diag = New-Object System.Windows.Forms.FolderBrowserDialog; if ($diag.ShowDialog() -eq "OK") { $Global:SrcLocalPath = $diag.SelectedPath; $Global:SrcIsFile = $false; Update-Directory $true } })
$BtnDstLoc.Add_Click({ $diag = New-Object System.Windows.Forms.FolderBrowserDialog; if ($diag.ShowDialog() -eq "OK") { $Global:DstLocalPath = $diag.SelectedPath; Update-Directory $false } })

$BtnDstNewF.Add_Click({
    $fName = [Microsoft.VisualBasic.Interaction]::InputBox("Enter new folder name:", "Create Folder", ""); if ([string]::IsNullOrWhiteSpace($fName)) { return }; $fName = $fName.Trim('/') 
    $Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
    if ($Global:DstProvider -eq "LOCAL" -and $Global:DstLocalPath) { try { New-Item -ItemType Directory -Path (Join-Path $Global:DstLocalPath $fName) -ErrorAction Stop | Out-Null } catch {} }
    elseif ($Global:DstProvider -eq "GCS") {
        $tempPh = Join-Path $Global:AppDir ".placeholder"; if (-not (Test-Path $tempPh)) { try { $null | Out-File -FilePath $tempPh -Encoding utf8 -ErrorAction Stop } catch {} }
        if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount" -and $Global:RcloneExe) {
            $destSub = if ($Global:DstPath) { "$($Global:DstPath.Trim('/'))/$fName/.placeholder" } else { "$fName/.placeholder" }
            $target = "${Global:GcsBridgeName}:$($CmbDstBucList.Text)/$destSub"
            $args = "copyto `"$tempPh`" `"$target`" --config `"$Global:TempConfig`""
            try { [System.Diagnostics.Process]::Start((New-Object System.Diagnostics.ProcessStartInfo -Property @{FileName=$Global:RcloneExe; Arguments=$args; WindowStyle="Hidden"; CreateNoWindow=$true})).WaitForExit() } catch {}
        } else {
            $destUri = if ($Global:DstPath) { "gs://$($CmbDstBucList.Text)/$($Global:DstPath.Trim('/'))/$fName/.placeholder" } else { "gs://$($CmbDstBucList.Text)/$fName/.placeholder" }
            $gcloudToolPath = if ($Global:GCloudBin) { Join-Path $Global:GCloudBin "gcloud.cmd" } else { "gcloud.cmd" }
            
            $projArg = ""
            if (-not [string]::IsNullOrWhiteSpace($CmbDstProjList.SelectedItem) -and $CmbDstProjList.SelectedItem -notmatch "No Project") {
                $projArg = " --project=`"$($CmbDstProjList.SelectedItem)`""
            }
            
            try { [System.Diagnostics.Process]::Start((New-Object System.Diagnostics.ProcessStartInfo -Property @{FileName="cmd.exe"; Arguments="/c `"`"$gcloudToolPath`" storage cp `"$tempPh`" `"$destUri`"$projArg`""; WindowStyle="Hidden"; CreateNoWindow=$true})).WaitForExit() } catch {}
        }
    } elseif ($Global:DstProvider -eq "GDRIVE") {
        $target = "${Global:RemoteName}:${Global:DstPath}$fName"
        if ($CmbDstProjList.SelectedItem -eq "Shared Drive" -and $Global:DriveMap.ContainsKey($CmbDstBucList.Text)) {
            $target = "${Global:RemoteName},team_drive=$($Global:DriveMap[$CmbDstBucList.Text]):${Global:DstPath}$fName"
        }
        $args = "mkdir `"$target`" --config `"$Global:TempConfig`""
        try { [System.Diagnostics.Process]::Start((New-Object System.Diagnostics.ProcessStartInfo -Property @{FileName=$Global:RcloneExe; Arguments=$args; WindowStyle="Hidden"; CreateNoWindow=$true})).WaitForExit() } catch {}
    }
    $Form.Cursor = [System.Windows.Forms.Cursors]::Default; Update-Directory $false
})

# --- 5. PROFILE ENGINE v2.0.0 (4 SYNC MODES, NON-BLOCKING TIMER RUNNER, DIFFERENCES PREVIEW, HEADLESS CLI) ---

function Clear-GcsStaleTrackers {
    try {
        $trackerBases = @(
            (Join-Path $env:APPDATA "gcloud\storage"),
            (Join-Path $env:APPDATA "gcloud\surface_data\storage"),
            (Join-Path $env:USERPROFILE ".gsutil")
        )
        $targetFolders = @("tracker-files", "tracker_files", "rsync", "parallel_composite_uploads")
        foreach ($base in $trackerBases) {
            if (Test-Path -LiteralPath $base) {
                foreach ($folder in $targetFolders) {
                    $targetDir = Join-Path $base $folder
                    if (Test-Path -LiteralPath $targetDir) {
                        Remove-Item -LiteralPath $targetDir -Recurse -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        }
    } catch {}
}

function Ensure-ProfileAdcForBridge($p, [bool]$useGCloud, [bool]$isHeadless) {
    if (($p.SrcProvider -eq "GCS" -or $p.DstProvider -eq "GCS") -and -not $useGCloud) {
        if ($Global:AppSettings.GcsAuthType -eq "ServiceAccount" -and -not [string]::IsNullOrWhiteSpace($Global:AppSettings.GcsServiceAccountKeyPath) -and (Test-Path -LiteralPath $Global:AppSettings.GcsServiceAccountKeyPath)) {
            $env:GOOGLE_APPLICATION_CREDENTIALS = $Global:AppSettings.GcsServiceAccountKeyPath
            return $true
        }
        if ($Global:AppSettings.ForceRcloneGcs -and (Test-RcloneRemoteHasToken $Global:GcsBridgeName)) {
            return $true
        }
        $adcPath = Join-Path $env:APPDATA "gcloud\application_default_credentials.json"
        if (-not (Test-Path -LiteralPath $adcPath)) {
            if ($isHeadless) { return $false }
            $gcloudToolPath = if ($Global:GCloudBin) { Join-Path $Global:GCloudBin "gcloud.cmd" } else { "gcloud.cmd" }
            try {
                $pInfo = New-Object System.Diagnostics.ProcessStartInfo
                $pInfo.FileName = "cmd.exe"
                $pInfo.Arguments = "/c `"`"$gcloudToolPath`" auth application-default login`""
                $pInfo.UseShellExecute = $false; $pInfo.CreateNoWindow = $false
                $proc = [System.Diagnostics.Process]::Start($pInfo)
                $proc.WaitForExit()
                if ($proc.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $adcPath)) { return $false }
            } catch { return $false }
        }
        if (Test-Path -LiteralPath $adcPath) { $env:GOOGLE_APPLICATION_CREDENTIALS = $adcPath; return $true }
        return $false
    }
    return $true
}

function Resolve-ProfileRemotePath($p, [bool]$isSrc, [bool]$forGCloud) {
    $prov = if ($isSrc) { $p.SrcProvider } else { $p.DstProvider }
    $loc = if ($isSrc) { $p.SrcLocal } else { $p.DstLocal }
    $path = if ($isSrc) { [string]$p.SrcPath } else { [string]$p.DstPath }
    $buc = if ($isSrc) { [string]$p.SrcBuc } else { [string]$p.DstBuc }
    $dType = if ($isSrc) { [int]$p.SrcDriveType } else { [int]$p.DstDriveType }

    if ($prov -eq "LOCAL") { return $loc }
    if ($forGCloud) {
        if ($prov -eq "GCS") {
            $u = "gs://$buc/$($path.Trim('/'))"
            return ($u -replace '(?<!gs:)/{2,}', '/')
        }
        return $loc
    }
    if ($prov -eq "GCS") {
        $u = "${Global:GcsBridgeName}:$buc/$path"
        return ($u -replace '(?<!:)/{2,}', '/')
    }
    if ($prov -eq "GDRIVE") {
        if ($dType -eq 1 -and -not [string]::IsNullOrWhiteSpace($buc)) {
            $tdId = ""
            if ($isSrc -and $p.PSObject.Properties['SrcDriveId'] -and -not [string]::IsNullOrWhiteSpace($p.SrcDriveId)) {
                $tdId = [string]$p.SrcDriveId
            } elseif (-not $isSrc -and $p.PSObject.Properties['DstDriveId'] -and -not [string]::IsNullOrWhiteSpace($p.DstDriveId)) {
                $tdId = [string]$p.DstDriveId
            } elseif ($Global:DriveMap.ContainsKey($buc)) {
                $tdId = [string]$Global:DriveMap[$buc]
            } elseif ($Global:RcloneExe -and (Test-RcloneRemoteHasToken $Global:RemoteName)) {
                try {
                    $d = Execute-Cli-Json -cmdArgs "backend drives `"${Global:RemoteName}:`" --config `"$Global:TempConfig`" --contimeout 15s --timeout 30s --json" -isRclone $true
                    if ($d) {
                        $dArray = if ($d -is [array]) { $d } else { @($d) }
                        foreach ($i in $dArray) { if ($i.name -and $i.id) { $Global:DriveMap[$i.name] = $i.id } }
                        if ($Global:DriveMap.ContainsKey($buc)) { $tdId = [string]$Global:DriveMap[$buc] }
                    }
                } catch {}
            }
            if (-not [string]::IsNullOrWhiteSpace($tdId)) {
                $u = "${Global:RemoteName},team_drive=${tdId}:$path"
                return ($u -replace '(?<!:)/{2,}', '/')
            }
        }
        $u = "${Global:RemoteName}:$path"
        return ($u -replace '(?<!:)/{2,}', '/')
    }
    return ""
}

function ConvertTo-RcloneExcludePatterns([string]$rawPattern) {
    $res = @()
    if ([string]::IsNullOrWhiteSpace($rawPattern)) { return $res }
    $p = ($rawPattern.Trim() -replace '\\', '/')
    while ($p.Contains('//')) { $p = $p -replace '//', '/' }

    # Patterns like *\System Volume Information\ or *\desktop.ini must match BOTH drive root (/foo) AND nested subfolders (**/foo)
    if ($p.StartsWith('*/')) {
        $tail = $p.Substring(2)
        if ($tail.EndsWith('/')) {
            $res += ('/' + $tail + '**')
            $res += ('**/' + $tail + '**')
        } else {
            $res += ('/' + $tail)
            $res += ('**/' + $tail)
        }
        return $res
    }

    if ($p.EndsWith('/')) {
        if ($p.StartsWith('/')) {
            $res += ($p + '**')
        } elseif ($p.StartsWith('**/')) {
            $tail = $p.Substring(3)
            $res += ('/' + $tail + '**')
            $res += ($p + '**')
        } else {
            $res += ('/' + $p + '**')
            $res += ('**/' + $p + '**')
        }
        return $res
    }

    if (-not $p.Contains('/') -and -not $p.Contains('*') -and -not $p.Contains('?')) {
        $res += ('/' + $p)
        $res += ('**/' + $p)
        $res += ('/' + $p + '/**')
        $res += ('**/' + $p + '/**')
        return $res
    }

    if (-not $p.Contains('/')) {
        $res += ('/' + $p)
        $res += ('**/' + $p)
        return $res
    }

    $res += $p
    return $res
}

function Format-FullSourcePath($Profile, [string]$relObj) {
    if ([string]::IsNullOrWhiteSpace($relObj)) { return "" }
    $clean = $relObj.Trim()
    if ($clean -match '^file://') { $clean = ($clean -replace '^file://', '') }
    if ($clean -match '^\([^)]+\)$' -or $clean -match '^(?:GCS bucket|Google drive root|Local file system)\b') { return $clean }
    if ($clean -match '^[A-Za-z]:\\' -or $clean -match '^\\\\' -or $clean -match '^gs://') { return $clean }
    if (-not $Profile) { return $clean }
    if ($Profile.SrcProvider -eq "LOCAL") {
        $root = [string]$Profile.SrcLocal
        if ([string]::IsNullOrWhiteSpace($root)) { return ($clean -replace '/', '\') }
        $rTrim = $root.TrimEnd('\')
        $relWin = ($clean.TrimStart('/', '\') -replace '/', '\')
        if ([string]::IsNullOrWhiteSpace($relWin)) { return $rTrim }
        return "$rTrim\$relWin"
    } elseif ($Profile.SrcProvider -eq "GCS") {
        $buc = [string]$Profile.SrcBuc
        $sub = ([string]$Profile.SrcPath).Trim('/')
        $rel = $clean.TrimStart('/')
        $u = if ($sub) { "gs://$buc/$sub/$rel" } else { "gs://$buc/$rel" }
        return ($u -replace '(?<!gs:)/{2,}', '/')
    } elseif ($Profile.SrcProvider -eq "GDRIVE") {
        $buc = [string]$Profile.SrcBuc
        $sub = ([string]$Profile.SrcPath).Trim('/')
        $rel = $clean.TrimStart('/')
        $pStr = if ($sub) { "$sub/$rel" } else { $rel }
        return "GDRIVE ($buc):/$pStr"
    }
    return $clean
}

function Build-ProfileCommandPlan {
    param(
        $Profile,
        [bool]$DryRun = $false,
        [string]$RetryFailedFile = "",
        [string[]]$RetryFailedDirs = @(),
        [string]$RunLogFile = "",
        [bool]$IsResumeRun = $false
    )
    [void](Ensure-ProfileSchema $Profile)
    $syncMode = $Profile.SyncMode
    $hasRetryDirs = ($RetryFailedDirs -and $RetryFailedDirs.Count -gt 0)
    $forceRclone = ($Global:AppSettings.ForceRcloneGcs -or $Profile.EnginePreference -eq "ForceRclone" -or $syncMode -in @("Move", "TwoWaySync") -or (-not [string]::IsNullOrWhiteSpace($RetryFailedFile)) -or $hasRetryDirs)
    $useGCloud = (-not $forceRclone) -and ($Global:AppSettings.GcsAuthType -ne "ServiceAccount") -and (
        ($Profile.SrcProvider -eq "LOCAL" -and $Profile.DstProvider -eq "GCS") -or
        ($Profile.SrcProvider -eq "GCS" -and $Profile.DstProvider -eq "LOCAL") -or
        ($Profile.SrcProvider -eq "GCS" -and $Profile.DstProvider -eq "GCS"))

    $rSrcBase = Resolve-ProfileRemotePath $Profile $true $false
    $rDstBase = Resolve-ProfileRemotePath $Profile $false $false
    $gSrcBase = Resolve-ProfileRemotePath $Profile $true $true
    $gDstBase = Resolve-ProfileRemotePath $Profile $false $true

    $reqThreads = if ($Profile.ProfileThreads -ge 1 -and $Profile.ProfileThreads -le 16) { [int]$Profile.ProfileThreads } else { [int]$Global:AppSettings.TransferThreads }
    if ($reqThreads -lt 1) { $reqThreads = 4 }
    if ($reqThreads -gt 16) { $reqThreads = 16 }
    $usesGDrive = ($Profile.SrcProvider -eq "GDRIVE" -or $Profile.DstProvider -eq "GDRIVE")
    $usesGcs = ($Profile.SrcProvider -eq "GCS" -or $Profile.DstProvider -eq "GCS")
    $driveCapped = $false
    $tThreads = $reqThreads
    if ($usesGDrive -and $tThreads -gt 4) {
        $tThreads = 4
        $driveCapped = $true
    }
    $tCheckers = if ($usesGDrive) { $tThreads } else { [math]::Max(8, ($tThreads * 2)) }
    $tStreams = 4
    $chunkSize = if ($usesGDrive) { "64M" } else { "Default" }
    $bufSize = "32M"
    $gProcCnt = [math]::Min(4, [math]::Max(1, [int][math]::Ceiling($tThreads / 4.0)))
    $gThreadCnt = [math]::Max(1, [int][math]::Ceiling($tThreads / [double]$gProcCnt))
    $rclonePerfFlags = @("--checkers", "$tCheckers", "--transfers", "$tThreads", "--multi-thread-streams", "$tStreams", "--buffer-size", $bufSize)
    if ($usesGDrive) {
        $rclonePerfFlags += @("--tpslimit", "$tThreads", "--drive-pacer-min-sleep", "50ms", "--drive-chunk-size", "64M")
        if ($Profile.SrcProvider -eq "GDRIVE" -and $Profile.DstProvider -eq "GDRIVE") {
            $rclonePerfFlags += "--drive-server-side-across-configs"
        }
    }
    if ($Global:AppSettings.DisableHttp2) {
        $rclonePerfFlags += "--disable-http2"
    }
    $cmdPreviewList = New-Object System.Collections.ArrayList
    $rLogLevel = if ($Global:AppSettings.IsDebugMode -or $Global:AppSettings.LogSkippedFiles) { "DEBUG" } else { "INFO" }
    $useFastList = ($Profile.SrcProvider -in @("GCS", "GDRIVE") -or $Profile.DstProvider -in @("GCS", "GDRIVE"))
    $incGlobal = if ($Profile.PSObject.Properties['IncludeGlobalFilters']) { [bool]$Profile.IncludeGlobalFilters } else { $true }
    $globalFiltList = if ($Global:AppSettings.CustomFilters -and $Global:AppSettings.CustomFilters.Count -gt 0) { @($Global:AppSettings.CustomFilters) } else { @($Global:DefaultFilters) }
    $profSpecific = if ($Profile.CustomFilters) { @($Profile.CustomFilters -split "\|" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) } else { @() }
    $mergedFilterSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $profFilters = @()
    if ($incGlobal) {
        foreach ($gf in $globalFiltList) { if (-not [string]::IsNullOrWhiteSpace($gf) -and $mergedFilterSet.Add($gf.Trim())) { $profFilters += $gf.Trim() } }
    }
    foreach ($pf in $profSpecific) { if (-not [string]::IsNullOrWhiteSpace($pf) -and $mergedFilterSet.Add($pf.Trim())) { $profFilters += $pf.Trim() } }
    $excItems = if ($Profile.Exclusions) { @($Profile.Exclusions -split "\|" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) } else { @() }
    $incItems = @()
    if ($Profile.PSObject.Properties['IncludedItems'] -and $Profile.IncludedItems) {
        $incItems = @($Profile.IncludedItems)
    }

    $excludeFile = ""
    $excludeRuleCount = 0
    if (-not $useGCloud) {
        $excludeSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $excludeLines = New-Object System.Collections.ArrayList
        foreach ($exc in $excItems) {
            $eClean = ($exc.Trim() -replace '\\', '/').Trim('/')
            if (-not [string]::IsNullOrWhiteSpace($eClean)) {
                foreach ($ep in @("/$eClean/**", "/$eClean")) {
                    if ($excludeSet.Add($ep)) { [void]$excludeLines.Add($ep) }
                }
            }
        }
        foreach ($cf in $profFilters) {
            foreach ($np in (ConvertTo-RcloneExcludePatterns $cf)) {
                if ($excludeSet.Add($np)) { [void]$excludeLines.Add($np) }
            }
        }
        $excludeRuleCount = $excludeLines.Count
        if ($excludeLines.Count -gt 0) {
            $excludeFile = [System.IO.Path]::GetFullPath((Join-Path $env:TEMP "excludes_$([guid]::NewGuid().ToString('N')).txt"))
            try { [System.IO.File]::WriteAllLines($excludeFile, $excludeLines.ToArray(), (New-Object System.Text.UTF8Encoding $false)) } catch {}
        }
    } else {
        $excludeRuleCount = $excItems.Count + $profFilters.Count
    }

    $batFile = Join-Path $env:TEMP "run_profile_$($Profile.Id)_$([guid]::NewGuid().ToString('N').Substring(0,6)).bat"
    $batContent = "@echo off`r`nsetlocal EnableDelayedExpansion`r`ncd /d `"$env:TEMP`"`r`nchcp 65001 >nul`r`n"
    if ($env:CLOUDSDK_PYTHON) { $batContent += "set CLOUDSDK_PYTHON=$env:CLOUDSDK_PYTHON`r`n" }
    if ($useGCloud) {
        $batContent += "set CLOUDSDK_STORAGE_PROCESS_COUNT=$gProcCnt`r`n"
        $batContent += "set CLOUDSDK_STORAGE_THREAD_COUNT=$gThreadCnt`r`n"
    }

    $gcsProj = if ($Profile.SrcProvider -eq "GCS" -and $Profile.SrcProj -and $Profile.SrcProj -notmatch "No Project") { $Profile.SrcProj } elseif ($Profile.DstProvider -eq "GCS" -and $Profile.DstProj -and $Profile.DstProj -notmatch "No Project") { $Profile.DstProj } else { "" }
    $gcloudToolPath = if ($Global:GCloudBin) { Join-Path $Global:GCloudBin "gcloud.cmd" } else { "gcloud.cmd" }

    $rcloneVerb = switch ($syncMode) { "Mirror" { "sync" } "Move" { "move" } "TwoWaySync" { "bisync" } default { "copy" } }
    $rcloneFileVerb = switch ($syncMode) { "Move" { "moveto" } default { "copyto" } }
    $dryFlag = if ($DryRun) { @("--dry-run") } else { @() }
    $rcRetries = if ($DryRun) { "1" } else { "5" }

    if ((-not [string]::IsNullOrWhiteSpace($RetryFailedFile) -or $hasRetryDirs) -and -not $useGCloud) {
        $batContent += "set LAST_ERR=0`r`n"
        if (-not [string]::IsNullOrWhiteSpace($RetryFailedFile) -and [System.IO.File]::Exists($RetryFailedFile) -and ((New-Object System.IO.FileInfo($RetryFailedFile)).Length -gt 0)) {
            $sSafe = if ($Profile.SrcProvider -eq "LOCAL" -and $rSrcBase.EndsWith('\')) { $rSrcBase + '\' } else { $rSrcBase }
            $dSafe = if ($Profile.DstProvider -eq "LOCAL" -and $rDstBase.EndsWith('\')) { $rDstBase + '\' } else { $rDstBase }
            $rc = @("copy", "`"$sSafe`"", "`"$dSafe`"", "--files-from-raw", "`"$RetryFailedFile`"", "--no-traverse", "--use-json-log", "--log-level", $rLogLevel, "--stats", "3s", "--partial-suffix", ".dtt-partial", "--config", "`"$Global:TempConfig`"", "--retries", $rcRetries, "--retries-sleep", "15s", "--low-level-retries", "10", "--contimeout", "30s") + $rclonePerfFlags + $dryFlag
            if ($gcsProj -and $gcsProj -match "^\d+$") { $rc += "--gcs-project-number=`"$gcsProj`"" }
            if ($Profile.SrcProvider -eq "GCS" -or $Profile.DstProvider -eq "GCS") { $rc += @("--gcs-bucket-policy-only", "--gcs-no-check-bucket") }
            $rcLine = "`"$Global:RcloneExe`" " + ($rc -join ' ')
            [void]$cmdPreviewList.Add(($rcLine -replace '--config "[^"]+"', '--config "<hidden>"'))
            $batContent += "$rcLine >> `"$RunLogFile`" 2>&1`r`n"
            $batContent += "if errorlevel 1 set LAST_ERR=!errorlevel!`r`n"
        }
        if ($hasRetryDirs) {
            foreach ($rDir in $RetryFailedDirs) {
                $dRel = ($rDir.Trim() -replace '\\', '/').Trim('/')
                if ([string]::IsNullOrWhiteSpace($dRel)) { continue }
                $sSub = if ($Profile.SrcProvider -eq "LOCAL") { Join-Path $rSrcBase ($dRel -replace '/', '\') } else { ("$rSrcBase/$dRel" -replace '(?<!:)/{2,}', '/') }
                $dSub = if ($Profile.DstProvider -eq "LOCAL") { Join-Path $rDstBase ($dRel -replace '/', '\') } else { ("$rDstBase/$dRel" -replace '(?<!:)/{2,}', '/') }
                $sSubSafe = if ($Profile.SrcProvider -eq "LOCAL" -and $sSub.EndsWith('\')) { $sSub + '\' } else { $sSub }
                $dSubSafe = if ($Profile.DstProvider -eq "LOCAL" -and $dSub.EndsWith('\')) { $dSub + '\' } else { $dSub }
                $rcD = @("copy", "`"$sSubSafe`"", "`"$dSubSafe`"", "--use-json-log", "--log-level", $rLogLevel, "--stats", "3s", "--partial-suffix", ".dtt-partial", "--config", "`"$Global:TempConfig`"", "--retries", $rcRetries, "--retries-sleep", "15s", "--low-level-retries", "10", "--contimeout", "30s") + $rclonePerfFlags + $dryFlag
                if ($gcsProj -and $gcsProj -match "^\d+$") { $rcD += "--gcs-project-number=`"$gcsProj`"" }
                if ($Profile.SrcProvider -eq "GCS" -or $Profile.DstProvider -eq "GCS") { $rcD += @("--gcs-bucket-policy-only", "--gcs-no-check-bucket") }
                if ($excludeFile) { $rcD += @("--exclude-from", "`"$excludeFile`"", "--ignore-case") }
                $rcDLine = "`"$Global:RcloneExe`" " + ($rcD -join ' ')
                [void]$cmdPreviewList.Add(($rcDLine -replace '--config "[^"]+"', '--config "<hidden>"'))
                $batContent += "$rcDLine >> `"$RunLogFile`" 2>&1`r`n"
                $batContent += "if errorlevel 1 set LAST_ERR=!errorlevel!`r`n"
            }
        }
        $batContent += "exit /b !LAST_ERR!`r`n"
    } elseif ($syncMode -eq "TwoWaySync") {
        $sSafe = if ($Profile.SrcProvider -eq "LOCAL" -and $rSrcBase.EndsWith('\')) { $rSrcBase + '\' } else { $rSrcBase }
        $dSafe = if ($Profile.DstProvider -eq "LOCAL" -and $rDstBase.EndsWith('\')) { $rDstBase + '\' } else { $rDstBase }
        $cPol = if ($Profile.ConflictPolicy -in @("newer","larger","path1","path2")) { $Profile.ConflictPolicy } else { "newer" }
        $maxDel = [math]::Min(100, [math]::Max(1, [int]$Profile.MaxDeletePercent))
        $rc = @("bisync", "`"$sSafe`"", "`"$dSafe`"", "--create-empty-src-dirs", "--conflict-resolve", $cPol, "--max-delete", "$maxDel", "--use-json-log", "--log-level", $rLogLevel, "--stats", "3s", "--config", "`"$Global:TempConfig`"", "--retries", $rcRetries, "--retries-sleep", "15s", "--low-level-retries", "10", "--contimeout", "30s") + $rclonePerfFlags + $dryFlag
        if (-not [bool]$Profile.BisyncInitialized) { $rc += "--resync" }
        if ($gcsProj -and $gcsProj -match "^\d+$") { $rc += "--gcs-project-number=`"$gcsProj`"" }
        if ($Profile.SrcProvider -eq "GCS" -or $Profile.DstProvider -eq "GCS") { $rc += @("--gcs-bucket-policy-only", "--gcs-no-check-bucket") }
        if ($excludeFile) { $rc += @("--exclude-from", "`"$excludeFile`"", "--ignore-case") }
        $rcLine = "`"$Global:RcloneExe`" " + ($rc -join ' ')
        [void]$cmdPreviewList.Add(($rcLine -replace '--config "[^"]+"', '--config "<hidden>"'))
        $batContent += "$rcLine >> `"$RunLogFile`" 2>&1`r`n"
    } elseif ($useGCloud -and $incItems.Count -gt 0 -and $excItems.Count -gt 0 -and -not $Profile.SrcIsFile) {
        foreach ($incObj in $incItems) {
            $incName = $incObj.Name
            $isDir = [bool]$incObj.IsDir
            if ($useGCloud) {
                $sT = if ($Profile.SrcProvider -eq "LOCAL") { Join-Path $gSrcBase $incName } else { "$gSrcBase/$incName" -replace '(?<!gs:)/{2,}', '/' }
                $dT = if ($Profile.DstProvider -eq "LOCAL") { Join-Path $gDstBase $incName } else { "$gDstBase/$incName" -replace '(?<!gs:)/{2,}', '/' }
                $sSafe = if ($Profile.SrcProvider -eq "LOCAL" -and $sT.EndsWith('\')) { $sT + '\' } else { $sT }
                $dSafe = if ($Profile.DstProvider -eq "LOCAL" -and $dT.EndsWith('\')) { $dT + '\' } else { $dT }
                if ($isDir) {
                    $gArgs = "storage rsync `"$sSafe`" `"$dSafe`" --recursive"
                    if ($syncMode -eq "Mirror") { $gArgs += " --delete-unmatched-destination-objects" }
                    if ($DryRun) { $gArgs += " --dry-run" }
                    if ($profFilters.Count -gt 0) {
                        $rxList = @()
                        foreach ($cf in $profFilters) { $rxList += ('.*' + ([regex]::Escape(($cf -replace '\\', '/')) -replace '\\\*', '.*' -replace '\\\?', '.' -replace '\\ ', ' ') + '.*') }
                        $gArgs += " -x `"(?i)(" + ($rxList -join '|') + ")`""
                    }
                } else {
                    $gArgs = "storage cp `"$sSafe`" `"$dSafe`""
                }
                if ($gcsProj) { $gArgs += " --project=`"$gcsProj`"" }
                if ($Global:AppSettings.IsDebugMode) { $gArgs += " --verbosity=debug" }
                $gArgs = $gArgs -replace '%', '%%'
                [void]$cmdPreviewList.Add("gcloud $gArgs")
                $batContent += "call `"$gcloudToolPath`" $gArgs >> `"$RunLogFile`" 2>&1`r`n"
            } else {
                $sT = if ($Profile.SrcProvider -eq "LOCAL") { Join-Path $rSrcBase $incName } else { "$rSrcBase/$incName" -replace '(?<!:)/{2,}', '/' }
                $dT = if ($Profile.DstProvider -eq "LOCAL") { Join-Path $rDstBase $incName } else { "$rDstBase/$incName" -replace '(?<!:)/{2,}', '/' }
                $sSafe = if ($Profile.SrcProvider -eq "LOCAL" -and $sT.EndsWith('\')) { $sT + '\' } else { $sT }
                $dSafe = if ($Profile.DstProvider -eq "LOCAL" -and $dT.EndsWith('\')) { $dT + '\' } else { $dT }
                if ($isDir) {
                    $rc = @($rcloneVerb, "`"$sSafe`"", "`"$dSafe`"", "--create-empty-src-dirs", "--use-json-log", "--log-level", $rLogLevel, "--stats", "3s", "--partial-suffix", ".dtt-partial", "--config", "`"$Global:TempConfig`"", "--retries", $rcRetries, "--retries-sleep", "15s", "--low-level-retries", "10", "--contimeout", "30s") + $rclonePerfFlags + $dryFlag
                    if ($useFastList) { $rc += "--fast-list" }
                    if ($excludeFile) { $rc += @("--exclude-from", "`"$excludeFile`"", "--ignore-case") }
                } else {
                    $rc = @($rcloneFileVerb, "`"$sSafe`"", "`"$dSafe`"", "--use-json-log", "--log-level", $rLogLevel, "--stats", "3s", "--partial-suffix", ".dtt-partial", "--config", "`"$Global:TempConfig`"", "--retries", $rcRetries, "--retries-sleep", "15s", "--low-level-retries", "10", "--contimeout", "30s") + $rclonePerfFlags + $dryFlag
                }
                if ($gcsProj -and $gcsProj -match "^\d+$") { $rc += "--gcs-project-number=`"$gcsProj`"" }
                if ($Profile.SrcProvider -eq "GCS" -or $Profile.DstProvider -eq "GCS") { $rc += @("--gcs-bucket-policy-only", "--gcs-no-check-bucket") }
                $rcLine = "`"$Global:RcloneExe`" " + ($rc -join ' ')
                [void]$cmdPreviewList.Add(($rcLine -replace '--config "[^"]+"', '--config "<hidden>"'))
                $batContent += "$rcLine >> `"$RunLogFile`" 2>&1`r`n"
            }
        }
    } else {
        if ($useGCloud) {
            $sSafe = if ($Profile.SrcProvider -eq "LOCAL" -and $gSrcBase.EndsWith('\')) { $gSrcBase + '\' } else { $gSrcBase }
            $dSafe = if ($Profile.DstProvider -eq "LOCAL" -and $gDstBase.EndsWith('\')) { $gDstBase + '\' } else { $gDstBase }
            if ($Profile.SrcIsFile) {
                $gArgs = "storage cp `"$sSafe`" `"$dSafe`""
            } else {
                $gArgs = "storage rsync `"$sSafe`" `"$dSafe`" --recursive"
                if ($syncMode -eq "Mirror") { $gArgs += " --delete-unmatched-destination-objects" }
                if ($DryRun) { $gArgs += " --dry-run" }
                if ($profFilters.Count -gt 0) {
                    $rxList = @()
                    foreach ($cf in $profFilters) { $rxList += ('.*' + ([regex]::Escape(($cf -replace '\\', '/')) -replace '\\\*', '.*' -replace '\\\?', '.' -replace '\\ ', ' ') + '.*') }
                    $gArgs += " -x `"(?i)(" + ($rxList -join '|') + ")`""
                }
            }
            if ($gcsProj) { $gArgs += " --project=`"$gcsProj`"" }
            if ($Global:AppSettings.IsDebugMode) { $gArgs += " --verbosity=debug" }
            $gArgs = $gArgs -replace '%', '%%'
            [void]$cmdPreviewList.Add("gcloud $gArgs")
            $batContent += "call `"$gcloudToolPath`" $gArgs >> `"$RunLogFile`" 2>&1`r`n"
        } else {
            $sSafe = if ($Profile.SrcProvider -eq "LOCAL" -and $rSrcBase.EndsWith('\')) { $rSrcBase + '\' } else { $rSrcBase }
            $dSafe = if ($Profile.DstProvider -eq "LOCAL" -and $rDstBase.EndsWith('\')) { $rDstBase + '\' } else { $rDstBase }
            if ($Profile.SrcIsFile) {
                $rc = @($rcloneFileVerb, "`"$sSafe`"", "`"$dSafe`"", "--use-json-log", "--log-level", $rLogLevel, "--stats", "3s", "--partial-suffix", ".dtt-partial", "--config", "`"$Global:TempConfig`"", "--retries", $rcRetries, "--retries-sleep", "15s", "--low-level-retries", "10", "--contimeout", "30s") + $rclonePerfFlags + $dryFlag
            } else {
                $rc = @($rcloneVerb, "`"$sSafe`"", "`"$dSafe`"", "--create-empty-src-dirs", "--use-json-log", "--log-level", $rLogLevel, "--stats", "3s", "--partial-suffix", ".dtt-partial", "--config", "`"$Global:TempConfig`"", "--retries", $rcRetries, "--retries-sleep", "15s", "--low-level-retries", "10", "--contimeout", "30s") + $rclonePerfFlags + $dryFlag
                if ($useFastList) { $rc += "--fast-list" }
                if ($excludeFile) { $rc += @("--exclude-from", "`"$excludeFile`"", "--ignore-case") }
            }
            if ($gcsProj -and $gcsProj -match "^\d+$") { $rc += "--gcs-project-number=`"$gcsProj`"" }
            if ($Profile.SrcProvider -eq "GCS" -or $Profile.DstProvider -eq "GCS") { $rc += @("--gcs-bucket-policy-only", "--gcs-no-check-bucket") }
            $rcLine = "`"$Global:RcloneExe`" " + ($rc -join ' ')
            [void]$cmdPreviewList.Add(($rcLine -replace '--config "[^"]+"', '--config "<hidden>"'))
            $batContent += "$rcLine >> `"$RunLogFile`" 2>&1`r`n"
        }
    }

    $batContent += "exit /b %ERRORLEVEL%`r`n"
    try { [System.IO.File]::WriteAllText($batFile, $batContent, (New-Object System.Text.UTF8Encoding $false)) } catch {}

    return [PSCustomObject]@{
        UseGCloud = $useGCloud
        EngineLabel = if ($useGCloud) { "Google Cloud SDK (gcloud storage)" } else { "Rclone ($rcloneVerb --use-json-log)" }
        BatFile = $batFile
        ExcludeFile = $excludeFile
        SrcBase = if ($useGCloud) { $gSrcBase } else { $rSrcBase }
        DstBase = if ($useGCloud) { $gDstBase } else { $rDstBase }
        RequestedThreads = $reqThreads
        EffectiveThreads = $tThreads
        Checkers = $tCheckers
        MultiThreadStreams = $tStreams
        TpsLimitLabel = if ($usesGDrive) { "$tThreads req/s (Google Drive safety)" } else { "Unlimited (GCS/Local)" }
        ChunkSize = $chunkSize
        DriveCapped = $driveCapped
        GCloudProcessCount = $gProcCnt
        GCloudThreadCount = $gThreadCnt
        ExclusionRuleCount = $excludeRuleCount
        CommandPreview = ($cmdPreviewList -join " ; ")
    }
}

function Append-JobRawLine($job, [string]$line) {
    if (-not $job -or [string]::IsNullOrWhiteSpace($line)) { return }
    $job.EventStore.WriteRawLine($line)
    [void]$job.RawTailLines.Add($line)
    if ($job.RawTailLines.Count -gt 150) { $job.RawTailLines.RemoveAt(0) }
    if (-not $job.IsHeadless -and $Global:SelectedProfileId -eq $job.Profile.Id -and $RtbLog) {
        $RtbLog.AppendText("$line`n")
        $RtbLog.ScrollToCaret()
        if ($RtbLog.Lines.Count -gt 150) {
            $cutPos = $RtbLog.GetFirstCharIndexFromLine(($RtbLog.Lines.Count - 150))
            if ($cutPos -gt 0) { $RtbLog.ReadOnly = $false; $RtbLog.Select(0, $cutPos); $RtbLog.SelectedText = ""; $RtbLog.ReadOnly = $true }
        }
    }
}

function Parse-JobLogLine($job, [string]$rawLine) {
    if ([string]::IsNullOrWhiteSpace($rawLine)) { return }
    $splitChunk = ($rawLine -replace "`r", "`n") -creplace '(?<=[^\r\n])(Copying\s+(?:file://|gs://)|Would\s+(?:copy|remove)\s+)', "`n`$1"
    foreach ($sub in ($splitChunk -split "`n")) {
        $l = $sub.Trim()
        if ([string]::IsNullOrWhiteSpace($l)) { continue }

        if (-not $job.IsDryRun -and $l -match "(?i)Reauthentication is needed|invalid_grant|Token has been expired or revoked|RefreshError|401 Unauthorized|Anonymous caller does not have|oauth2: token expired") {
            if (-not $job.AuthExpired) {
                $job.AuthExpired = $true
                Append-JobRawLine $job "AUTH EXPIRED: Session token expired mid-transfer. Halting safely so you can re-authenticate and resume."
                try { if ($job.Process -and -not $job.Process.HasExited) { Start-Process "taskkill.exe" -ArgumentList "/PID $($job.Process.Id) /T /F" -WindowStyle Hidden -Wait } } catch {}
            }
        }
        if (-not $job.IsDryRun -and $l -match "(?i)userRateLimitExceeded|upload limit error|quota exceeded|RATE_LIMIT_EXCEEDED|rateLimitExceeded") {
            if (-not $job.QuotaReached) {
                $job.QuotaReached = $true
                Append-JobRawLine $job "QUOTA LIMIT REACHED: Circuit breaker halted transfer safely."
                try { if ($job.Process -and -not $job.Process.HasExited) { Start-Process "taskkill.exe" -ArgumentList "/PID $($job.Process.Id) /T /F" -WindowStyle Hidden -Wait } } catch {}
            }
        }

        if ($l.StartsWith("{")) {
            $jLevel = [DataTransferTool.TransferEventStore]::FastExtractJsonString($l, "level")
            $jMsg = [DataTransferTool.TransferEventStore]::FastExtractJsonString($l, "msg")
            $jObj = [DataTransferTool.TransferEventStore]::FastExtractJsonString($l, "object")
            $jSize = [DataTransferTool.TransferEventStore]::FastExtractJsonLong($l, "size")
            $jTimeRaw = [DataTransferTool.TransferEventStore]::FastExtractJsonString($l, "time")
            $evTime = if ($jTimeRaw -and $jTimeRaw.Length -ge 19) { $jTimeRaw.Substring(11, 8) } else { (Get-Date -Format "HH:mm:ss") }

            if ($l.IndexOf('"stats":', [System.StringComparison]::Ordinal) -ge 0) {
                try {
                    $jStatsWrap = $l | ConvertFrom-Json -ErrorAction Stop
                    $st = $jStatsWrap.stats
                    if ($st) {
                        if ($null -ne $st.speed -and [double]$st.speed -gt 0) {
                            $job.LastSpeed = [DataTransferTool.TransferEventStore]::FormatBytes([long]$st.speed) + "/s"
                        }
                        if ($null -ne $st.bytes) { $job.BytesTransferred = [long]$st.bytes }
                        if ($null -ne $st.totalBytes) { $job.TotalBytes = [long]$st.totalBytes }
                        if ($null -ne $st.transfers) { $job.StatsTransfers = [long]$st.transfers }
                        if ($null -ne $st.totalTransfers) { $job.StatsTotalTransfers = [long]$st.totalTransfers }
                        if ($null -ne $st.checks -and $job.PSObject.Properties['StatsChecks']) {
                            $newChk = [long]$st.checks
                            if ($newChk -gt [long]$job.StatsChecks) { $job.StatsChecks = $newChk }
                        }
                        if ($null -ne $st.totalChecks -and $job.PSObject.Properties['StatsTotalChecks']) {
                            $newTotChk = [long]$st.totalChecks
                            if ($newTotChk -gt [long]$job.StatsTotalChecks) { $job.StatsTotalChecks = $newTotChk }
                        }
                        if ($job.PSObject.Properties['CheckingItems']) { $job.CheckingItems = if ($st.checking) { @($st.checking) } else { @() } }
                        if ($null -ne $st.eta) { $job.EtaSeconds = [long]$st.eta } else { $job.EtaSeconds = -1 }
                        $job.ActiveTransfers = if ($st.transferring) { @($st.transferring) } else { @() }
                        $inFlightCnt = $job.ActiveTransfers.Count
                        $knownTot = [math]::Max([long]$job.StatsTotalTransfers, ($job.Copied + $inFlightCnt))
                        if ($knownTot -gt $job.TotalItems) { $job.TotalItems = $knownTot }
                        $job.EventStore.Dirty = $true
                        if (-not $job.IsDryRun) {
                            $mStat = Get-JobProgressMetrics $job
                            $maxT = if ($job.Plan -and $job.Plan.PSObject.Properties['EffectiveThreads'] -and $job.Plan.EffectiveThreads -gt 0) { $job.Plan.EffectiveThreads } else { [int]$Global:AppSettings.TransferThreads }
                            $etaPart = if ($mStat.EtaText) { $mStat.EtaText } else { "" }
                            $effSkpStat = [long]$job.Skipped
                            if ($job.PSObject.Properties['StatsChecks'] -and [long]$job.StatsChecks -gt 0) {
                                $chkS = [math]::Max([long]0, ([long]$job.StatsChecks - [long]$job.Copied - [long]$job.Failed))
                                if ($chkS -gt $effSkpStat) { $effSkpStat = $chkS }
                            }
                            Append-JobRawLine $job "[STATS]  Active Threads: $inFlightCnt/$maxT | Speed: $($job.LastSpeed) ($($mStat.Percent)%)$etaPart | Done: $($job.Copied) copied, $effSkpStat skipped, $($job.Failed) failed"
                        }
                    }
                } catch {
                    $spVal = [DataTransferTool.TransferEventStore]::FastExtractJsonDouble($l, "speed")
                    if ($spVal -gt 0) { $job.LastSpeed = [DataTransferTool.TransferEventStore]::FormatBytes([long]$spVal) + "/s" }
                    $bVal = [DataTransferTool.TransferEventStore]::FastExtractJsonLong($l, "bytes")
                    if ($bVal -gt 0) { $job.BytesTransferred = $bVal }
                    $tbVal = [DataTransferTool.TransferEventStore]::FastExtractJsonLong($l, "totalBytes")
                    if ($tbVal -gt 0) { $job.TotalBytes = $tbVal }
                    $trVal = [DataTransferTool.TransferEventStore]::FastExtractJsonLong($l, "transfers")
                    if ($trVal -gt 0) { $job.StatsTransfers = $trVal }
                    $stTot = [DataTransferTool.TransferEventStore]::FastExtractJsonLong($l, "totalTransfers")
                    if ($stTot -gt 0) { $job.StatsTotalTransfers = $stTot; if ($stTot -gt $job.TotalItems) { $job.TotalItems = $stTot } }
                    $etaVal = [DataTransferTool.TransferEventStore]::FastExtractJsonLong($l, "eta")
                    if ($etaVal -ge 0) { $job.EtaSeconds = $etaVal }
                    $chkVal = [DataTransferTool.TransferEventStore]::FastExtractJsonLong($l, "checks")
                    if ($job.PSObject.Properties['StatsChecks'] -and $chkVal -gt [long]$job.StatsChecks) { $job.StatsChecks = $chkVal }
                    $job.EventStore.Dirty = $true
                }
            } elseif ($job.IsDryRun -and $jObj -and $jMsg -match "(?i)Skipped (copy|move|update) as --dry-run") {
                $job.EventStore.AddEvent($evTime, "COPIED", $jObj, $jSize, "", "Will Copy/Update (Dry Run)", "")
                $job.Copied++
            } elseif ($job.IsDryRun -and $jObj -and $jMsg -match "(?i)Skipped delete as --dry-run") {
                $job.EventStore.AddEvent($evTime, "WARNING", $jObj, $jSize, "", "Will DELETE (Dry Run)", "")
                $job.Deleted++
            } elseif ($jObj -and $jMsg -cmatch "^(Copied|Moved)\b") {
                $job.EventStore.AddEvent($evTime, "COPIED", $jObj, $jSize, $job.LastSpeed, $jMsg, "")
                Append-JobRawLine $job "[COPIED]  $jObj ($([DataTransferTool.TransferEventStore]::FormatBytes($jSize)))  |  $($job.LastSpeed)"
                $job.Copied++
            } elseif ($jObj -and $jMsg -cmatch "^Deleted\b") {
                $job.EventStore.AddEvent($evTime, "WARNING", $jObj, $jSize, "", $jMsg, "")
                Append-JobRawLine $job "[DELETED] $jObj"
                $job.Deleted++
            } elseif ($jObj -and ($jMsg -cmatch "^Unchanged skipping|^Excluded|^Size and modification time the same|^Sizes identical")) {
                $job.EventStore.AddEvent($evTime, "SKIPPED", $jObj, $jSize, "", $jMsg, "")
                $job.Skipped++
            } elseif ($jLevel -eq "error") {
                $errTarget = if ($jObj) { $jObj } else { "(Transfer Error)" }
                $errReason = if ($jMsg) { $jMsg } else { $l }
                $job.EventStore.AddEvent($evTime, "FAILED", $errTarget, $jSize, "", $errReason, $jObj)
                Append-JobRawLine $job "[FAILED]  $errTarget  |  $errReason"
                $job.Failed++
            } elseif ($jLevel -eq "warning") {
                $warnTarget = if ($jObj) { $jObj } else { "(Warning)" }
                $warnReason = if ($jMsg) { $jMsg } else { $l }
                $job.EventStore.AddEvent($evTime, "WARNING", $warnTarget, $jSize, "", $warnReason, "")
                Append-JobRawLine $job "[WARN]    $warnTarget  |  $warnReason"
            }
        } elseif ($job.IsDryRun -and $l -cmatch "^Would copy\s+(.+?)\s+to\s+(.+)$") {
            $job.EventStore.AddEvent((Get-Date -Format "HH:mm:ss"), "COPIED", $Matches[1].Trim(), 0, "", "Will Copy -> $($Matches[2].Trim())", "")
            $job.Copied++
        } elseif ($job.IsDryRun -and $l -cmatch "^Would remove\s+(.+)$") {
            $job.EventStore.AddEvent((Get-Date -Format "HH:mm:ss"), "WARNING", $Matches[1].Trim(), 0, "", "Will DELETE (Dry Run)", "")
            $job.Deleted++
        } elseif ($l -cmatch "^Copying\s+(.+?)\s+to\s+(.+)$") {
            $gSrcRaw = $Matches[1].Trim()
            $gDstRaw = $Matches[2].Trim()
            $gSizeBytes = [long]0
            $localProbe = ""
            if ($gSrcRaw -match '^file://(.+)$') { $localProbe = ($Matches[1] -replace '/', '\') }
            elseif ($gDstRaw -match '^file://(.+)$') { $localProbe = ($Matches[1] -replace '/', '\') }
            elseif ($gSrcRaw -match '^[A-Za-z]:\\') { $localProbe = $gSrcRaw }
            if ($localProbe) {
                try {
                    if ([System.IO.File]::Exists($localProbe)) {
                        $gSizeBytes = (New-Object System.IO.FileInfo($localProbe)).Length
                    }
                } catch {}
            }
            if ($gSizeBytes -gt 0) {
                $job.BytesTransferred = [long]$job.BytesTransferred + $gSizeBytes
                if ($job.PSObject.Properties['Stopwatch'] -and $job.Stopwatch -and $job.Stopwatch.Elapsed.TotalSeconds -gt 0.25) {
                    $avgRate = [long]($job.BytesTransferred / $job.Stopwatch.Elapsed.TotalSeconds)
                    if ($avgRate -gt 0) { $job.LastSpeed = [DataTransferTool.TransferEventStore]::FormatBytes($avgRate) + "/s" }
                }
            }
            $dispFile = ($gSrcRaw -replace '^file://', '')
            $job.EventStore.AddEvent((Get-Date -Format "HH:mm:ss"), "COPIED", $dispFile, $gSizeBytes, $job.LastSpeed, "Copied via gcloud", "")
            $szTag = if ($gSizeBytes -gt 0) { " ($([DataTransferTool.TransferEventStore]::FormatBytes($gSizeBytes)))" } else { "" }
            Append-JobRawLine $job "[COPIED]  $dispFile$szTag  |  $($job.LastSpeed)"
            $job.Copied++
        } elseif ($l -cmatch "^Removing\s+(.+)$") {
            $job.EventStore.AddEvent((Get-Date -Format "HH:mm:ss"), "WARNING", $Matches[1].Trim(), 0, "", "Deleted via gcloud Mirror", "")
            Append-JobRawLine $job "[DELETED] $($Matches[1].Trim())"
            $job.Deleted++
        } elseif ($l -cmatch "^Skipping existing(?: destination)? item\s+(.+)$") {
            $job.EventStore.AddEvent((Get-Date -Format "HH:mm:ss"), "SKIPPED", $Matches[1].Trim(), 0, "", "Unchanged", "")
            $job.Skipped++
        } elseif ($l -match "^(?:ERROR|CRITICAL|Fatal error|unknown flag|Command \S+ needs)(?:\s*\([^)]*\))?:?\s+(.+)$") {
            $errFileTarget = "(CLI Error)"
            $errDetail = $l
            if ($l -match '((?:gs|file)://[^\s"''<>]+)') {
                $rawUri = $Matches[1].TrimEnd(':', ',', '.', ';')
                try { $errFileTarget = [System.Uri]::UnescapeDataString($rawUri) } catch { $errFileTarget = $rawUri }
                if ($errFileTarget -match '^file://') { $errFileTarget = ($errFileTarget -replace '^file://', '') }
            }
            $job.EventStore.AddEvent((Get-Date -Format "HH:mm:ss"), "FAILED", $errFileTarget, 0, "", $errDetail, "")
            Append-JobRawLine $job "[FAILED]  $errFileTarget  |  $errDetail"
            $job.Failed++
        } elseif ($Global:AppSettings.IsDebugMode) {
            Append-JobRawLine $job $l
        }
    }
}

function Start-NextQueuedProfileIfIdle {
    foreach ($k in $Global:ActiveJobs.Keys) {
        if (-not $Global:ActiveJobs[$k].IsPaused) { return }
    }
    if ($Global:TransferQueue.Count -gt 0) {
        $nextId = $Global:TransferQueue[0]
        $Global:TransferQueue.RemoveAt(0)
        Start-ProfileJob $nextId $false $true
    }
}

function Test-ProfileEndpointsReady($p, [bool]$isHeadless = $false) {
    if ($p.SrcProvider -eq "GCS" -and -not (Test-ValidGcsBucketName $p.SrcBuc)) {
        if (-not $isHeadless) { [System.Windows.Forms.MessageBox]::Show("Source GCS Bucket is missing or invalid for profile '$($p.Name)'.`r`n`r`nOpen Modify Profile -> 2. Source & Destination, select the bucket, and click Save Profile.", "Missing GCS Bucket", "OK", "Warning") | Out-Null }
        return $false
    }
    if ($p.DstProvider -eq "GCS" -and -not (Test-ValidGcsBucketName $p.DstBuc)) {
        if (-not $isHeadless) { [System.Windows.Forms.MessageBox]::Show("Destination GCS Bucket is missing or invalid for profile '$($p.Name)'.`r`n`r`nOpen Modify Profile -> 2. Source & Destination, select the bucket, and click Save Profile.", "Missing GCS Bucket", "OK", "Warning") | Out-Null }
        return $false
    }
    return $true
}

function Start-ProfileJob([string]$profileId, [bool]$retryFailedOnly = $false, [bool]$bypassInteractivePrompts = $false, [bool]$isHeadless = $false) {
    $p = Get-ProfileById $profileId
    if (-not $p) { return $null }
    [void](Ensure-ProfileSchema $p)
    if (-not (Test-ProfileEndpointsReady $p $isHeadless)) { return $null }

    # Instant wake-up if this profile is currently paused in memory
    if ($Global:ActiveJobs.ContainsKey($profileId)) {
        if ($Global:ActiveJobs[$profileId].IsPaused) {
            Pause-Or-ResumeProfileJob $profileId
        }
        return $Global:ActiveJobs[$profileId]
    }

    # Sequential Queue + Preemptible Pause check
    if (-not $isHeadless) {
        $runningId = $null
        foreach ($k in $Global:ActiveJobs.Keys) {
            if (-not $Global:ActiveJobs[$k].IsPaused) { $runningId = $k; break }
        }
        if ($runningId) {
            $rp = Get-ProfileById $runningId
            $choice = [System.Windows.Forms.MessageBox]::Show(
                "Profile '$($rp.Name)' is currently running.`r`n`r`n- Click YES to Pause '$($rp.Name)' immediately and start '$($p.Name)' now.`r`n- Click NO to add '$($p.Name)' to the Transfer Queue.`r`n- Click CANCEL to do nothing.",
                "Active Transfer Running",
                [System.Windows.Forms.MessageBoxButtons]::YesNoCancel,
                [System.Windows.Forms.MessageBoxIcon]::Question
            )
            if ($choice -eq "Cancel") { return $null }
            if ($choice -eq "No") { Add-ProfileToQueue $profileId; return $null }
            Pause-Or-ResumeProfileJob $runningId
        }
    }

    # Destructive mode safety prompt unless already previewed or headless
    if (-not $bypassInteractivePrompts -and -not $isHeadless -and $p.SyncMode -in @("Mirror", "Move")) {
        $warnMsg = if ($p.SyncMode -eq "Mirror") { "Mirror mode will DELETE destination files that do not exist in the Source." } else { "Move mode will DELETE source files after verified transfer." }
        if ([System.Windows.Forms.MessageBox]::Show("$warnMsg`r`n`r`nProceed with '$($p.Name)'?", "Confirm $($p.SyncMode) Mode", "YesNo", "Warning") -ne "Yes") { return $null }
    }

    # Remove from queue if it was queued
    if ($Global:TransferQueue.Contains($profileId)) { [void]$Global:TransferQueue.Remove($profileId) }

    $isResumeRun = ($p.Status -in @("Active", "Error", "Aborted", "Auth Expired", "Resuming", "Paused"))
    $retryTempFile = ""
    $retryDirsTempFile = ""
    [string[]]$retryDirsList = @()
    [int]$retriedDirCount = 0
    [int]$retriedFileCount = 0
    if ($retryFailedOnly) {
        $retryTempFile = [System.IO.Path]::GetFullPath((Join-Path $env:TEMP "retry_failed_$([guid]::NewGuid().ToString('N')).txt"))
        $retryDirsTempFile = [System.IO.Path]::GetFullPath((Join-Path $env:TEMP "retry_dirs_$([guid]::NewGuid().ToString('N')).txt"))
        $localSrcRoot = if ($p.SrcProvider -eq "LOCAL" -and -not [string]::IsNullOrWhiteSpace($p.SrcLocal)) { $p.SrcLocal } else { "" }
        try {
            $retriedFileCount = [DataTransferTool.TransferEventStore]::ExportFailedTargets($p.FailedListPath, $p.CsvLogPath, $retryTempFile, $retryDirsTempFile, $localSrcRoot, [ref]$retriedDirCount)
        } catch {}
        if ($retriedDirCount -gt 0 -and [System.IO.File]::Exists($retryDirsTempFile)) {
            try { $retryDirsList = @([System.IO.File]::ReadAllLines($retryDirsTempFile) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) } catch { $retryDirsList = @() }
        }
        try { if ($retryDirsTempFile -and [System.IO.File]::Exists($retryDirsTempFile)) { [System.IO.File]::Delete($retryDirsTempFile) } } catch {}
        if ($retriedFileCount -le 0) {
            try { if ($retryTempFile -and [System.IO.File]::Exists($retryTempFile)) { [System.IO.File]::Delete($retryTempFile) } } catch {}
            $retryTempFile = ""
        }
        if ($retriedFileCount -le 0 -and $retryDirsList.Count -le 0) {
            if (-not $isHeadless) { [System.Windows.Forms.MessageBox]::Show("No retryable failed files or directories were found for profile '$($p.Name)'.", "No Failed Files", "OK", "Information") | Out-Null }
            return $null
        }
    }

    $startTimeSafe = Get-Date -Format "yyyyMMdd_HHmmss"
    $cleanName = $p.Name -replace '[\\/:*?"<>|]', '_'
    $runTag = if ($retryFailedOnly) { "retry" } elseif ($isResumeRun) { "resume" } else { "run" }
    $runTypeLabel = if ($retryFailedOnly) { "Retry Failed" } elseif ($isResumeRun) { "Resume" } else { "Full Run" }
    $logDir = "C:\data_transfer_log\"
    if (-not (Test-Path -LiteralPath $logDir)) { try { New-Item -ItemType Directory -Path $logDir -Force | Out-Null } catch {} }

    $appendResumeLogs = ($isResumeRun -and (-not $retryFailedOnly))
    $logPath = if ($appendResumeLogs -and $p.LogFilePath -and [System.IO.File]::Exists($p.LogFilePath)) { $p.LogFilePath } else { Join-Path $logDir "${cleanName}_${startTimeSafe}_${runTag}.txt" }
    $csvLogPath = if ($appendResumeLogs -and $p.CsvLogPath -and [System.IO.File]::Exists($p.CsvLogPath)) { $p.CsvLogPath } else { Join-Path $logDir "${cleanName}_${startTimeSafe}_${runTag}_events.csv" }
    $htmlLogPath = Join-Path $logDir "${cleanName}_${startTimeSafe}_${runTag}.html"
    $failedListPath = Join-Path $Global:AppDir "failed_$($p.Id).txt"
    $runLogFile = [System.IO.Path]::GetFullPath((Join-Path $env:TEMP "transfer_run_$([guid]::NewGuid().ToString('N')).log"))
    try { [System.IO.File]::WriteAllText($runLogFile, "", (New-Object System.Text.UTF8Encoding $false)) } catch {}

    $plan = Build-ProfileCommandPlan -Profile $p -DryRun $false -RetryFailedFile $retryTempFile -RetryFailedDirs $retryDirsList -RunLogFile $runLogFile -IsResumeRun $isResumeRun
    $curEngineTag = if ($plan.UseGCloud) { "gcloud" } else { "Rclone" }
    if ($p.SyncMode -eq "Mirror" -and -not $isHeadless -and -not $bypassInteractivePrompts -and -not [string]::IsNullOrWhiteSpace($p.LastEngineUsed) -and $p.LastEngineUsed -ne $curEngineTag) {
        $engAns = [System.Windows.Forms.MessageBox]::Show(
            "Engine Switch Warning (Mirror Mode):`r`n`r`nProfile '$($p.Name)' was previously mirrored using '$($p.LastEngineUsed)', but is now set to run using '$curEngineTag'.`r`n`r`nSwitching between Rclone and gcloud on the same Mirror destination can cause unintended deletions of directory markers or differently-excluded files.`r`n`r`nDo you want to continue anyway?",
            "Mirror Engine Switch Warning",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning
        )
        if ($engAns -ne "Yes") {
            foreach ($tf in @($runLogFile, $plan.BatFile, $plan.ExcludeFile)) { try { if ($tf -and [System.IO.File]::Exists($tf)) { [System.IO.File]::Delete($tf) } } catch {} }
            return $null
        }
    }
    if (-not (Ensure-ProfileAdcForBridge $p $plan.UseGCloud $isHeadless)) {
        if (-not $isHeadless) { [System.Windows.Forms.MessageBox]::Show("Application Default Credentials (ADC) are required to bridge GCS.", "Authentication Required", "OK", "Warning") | Out-Null }
        return $null
    }
    if (-not $isResumeRun) { Clear-GcsStaleTrackers }

    $store = New-Object DataTransferTool.TransferEventStore(2500, 10000)
    $store.OpenStreams($csvLogPath, $logPath, $failedListPath, ($isResumeRun -and (-not $retryFailedOnly)))
    if ($retryFailedOnly -and $retryDirsList.Count -gt 0) {
        $retrySummaryMsg = "Retrying $retriedFileCount failed file(s) and $($retryDirsList.Count) failed directory(s)..."
        $store.WriteRawLine("[INFO] $retrySummaryMsg")
    }

    $resumeCount = if ($isResumeRun) { [int]$p.ResumeCount + 1 } else { 0 }
    if (-not $isResumeRun -or [string]::IsNullOrWhiteSpace($p.StartDate)) { $p.StartDate = (Get-Date -Format "MM/dd/yyyy HH:mm") }
    if ($isResumeRun) {
        $p.LastResumedDate = (Get-Date -Format "MM/dd/yyyy HH:mm")
        $store.WriteRawLine("`r`n================ RESUME SESSION ($startTimeSafe | Attempt #$resumeCount) ================")
    }
    $p.Status = if ($isResumeRun) { "Resuming" } else { "Running" }
    $p.LogFilePath = $logPath; $p.CsvLogPath = $csvLogPath; $p.HtmlLogPath = $htmlLogPath; $p.FailedListPath = $failedListPath; $p.ResumeCount = $resumeCount
    Save-Tasks

    $pInfo = New-Object System.Diagnostics.ProcessStartInfo
    $pInfo.FileName = "cmd.exe"
    $pInfo.Arguments = "/c `"$($plan.BatFile)`""
    $pInfo.UseShellExecute = $false; $pInfo.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process; $proc.StartInfo = $pInfo
    [void]$proc.Start()

    $totalItems = if ($retryTempFile -and [System.IO.File]::Exists($retryTempFile)) {
        @([System.IO.File]::ReadAllLines($retryTempFile) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
    } elseif ($isResumeRun -and $p.TotalSourceItems -gt 0) {
        [long]$p.TotalSourceItems
    } else { 0 }

    $job = [PSCustomObject]@{
        Profile = $p
        Process = $proc
        Plan = $plan
        RunLogFile = $runLogFile
        LastSize = [long]0
        EventStore = $store
        RawTailLines = (New-Object System.Collections.ArrayList)
        IsPaused = $false
        IsDryRun = $false
        IsHeadless = $isHeadless
        StoppedByUser = $false
        AuthExpired = $false
        QuotaReached = $false
        Stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        UiRefreshSw = [System.Diagnostics.Stopwatch]::StartNew()
        Copied = [long]0
        Skipped = [long]0
        Failed = [long]0
        Deleted = [long]0
        TotalItems = $totalItems
        BytesTransferred = [long]0
        TotalBytes = [long]0
        StatsTransfers = [long]0
        StatsTotalTransfers = [long]0
        StatsChecks = [long]0
        StatsTotalChecks = [long]0
        CheckingItems = @()
        EtaSeconds = [long]-1
        ActiveTransfers = @()
        LastSpeed = "N/A"
        LogPath = $logPath
        CsvLogPath = $csvLogPath
        HtmlLogPath = $htmlLogPath
        RunType = $runTypeLabel
        FailedListPath = $failedListPath
        RetryTempFile = $retryTempFile
        ResumeCount = $resumeCount
    }

    $Global:ActiveJobs[$profileId] = $job
    Append-JobRawLine $job "--- TRANSFER STARTED: $($p.Name) | Mode: $(Get-SyncModeLabel $p.SyncMode) | Engine: $($plan.EngineLabel) ---"
    if ($plan.UseGCloud) {
        Append-JobRawLine $job "--- CONCURRENCY: Requested=$($plan.RequestedThreads) | gcloud Processes=$($plan.GCloudProcessCount) x Threads=$($plan.GCloudThreadCount) (Total=$($plan.GCloudProcessCount * $plan.GCloudThreadCount)) ---"
    } else {
        $capNote = if ($plan.DriveCapped) { " (Auto-capped from $($plan.RequestedThreads) for Google Drive 403 safety)" } else { "" }
        Append-JobRawLine $job "--- CONCURRENCY: Transfers=$($plan.EffectiveThreads)$capNote | Checkers=$($plan.Checkers) | Multi-Thread Streams=$($plan.MultiThreadStreams) | Chunk=$($plan.ChunkSize) | TPS Limit=$($plan.TpsLimitLabel) ---"
    }
    if (-not [string]::IsNullOrWhiteSpace($plan.CommandPreview)) {
        Append-JobRawLine $job "--- COMMAND: $($plan.CommandPreview) ---"
    }
    if (-not $isHeadless) {
        $Global:SelectedProfileId = $profileId
        Sync-TasksToUI
        Select-ProfileInBottomPane $profileId
        if (-not $Global:JobTimer.Enabled) { $Global:JobTimer.Start() }
    }
    return $job
}

function Pause-Or-ResumeProfileJob([string]$profileId) {
    if (-not $Global:ActiveJobs.ContainsKey($profileId)) { return }
    $job = $Global:ActiveJobs[$profileId]
    if (-not $job.Process -or $job.Process.HasExited) { return }
    if (-not $job.IsPaused) {
        if ([DataTransferTool.ProcessTreeHelper]::SetTreeSuspended($job.Process.Id, $true)) {
            $job.IsPaused = $true
            $job.Stopwatch.Stop()
            Append-JobRawLine $job "PAUSED: Process tree suspended cleanly (<5ms). You may run another profile or resume anytime."
            Sync-TasksToUI
            if ($Global:SelectedProfileId -eq $profileId) { Select-ProfileInBottomPane $profileId }
        }
    } else {
        if ([DataTransferTool.ProcessTreeHelper]::SetTreeSuspended($job.Process.Id, $false)) {
            $job.IsPaused = $false
            $job.Stopwatch.Start()
            Append-JobRawLine $job "RESUMED: Process tree resumed instantaneously from exact pause point."
            Sync-TasksToUI
            if ($Global:SelectedProfileId -eq $profileId) { Select-ProfileInBottomPane $profileId }
        }
    }
}

function Stop-ProfileJob([string]$profileId, [bool]$skipConfirm = $false) {
    if (-not $Global:ActiveJobs.ContainsKey($profileId)) { return }
    $job = $Global:ActiveJobs[$profileId]
    if (-not $skipConfirm) {
        if ([System.Windows.Forms.MessageBox]::Show("Abort active transfer '$($job.Profile.Name)'?", "Confirm Abort", "YesNo", "Warning") -ne "Yes") { return }
    }
    $job.StoppedByUser = $true
    Append-JobRawLine $job "STOP REQUESTED: Terminating transfer process..."
    if ($job.IsPaused -and $job.Process -and -not $job.Process.HasExited) {
        [void][DataTransferTool.ProcessTreeHelper]::SetTreeSuspended($job.Process.Id, $false)
        $job.IsPaused = $false
    }
    try {
        if ($job.Process -and -not $job.Process.HasExited) {
            Start-Process "taskkill.exe" -ArgumentList "/PID $($job.Process.Id) /T /F" -WindowStyle Hidden -Wait
        }
    } catch {}
}

function Drain-JobLogStream($job) {
    if (-not $job -or [string]::IsNullOrWhiteSpace($job.RunLogFile)) { return }
    try {
        if ([System.IO.File]::Exists($job.RunLogFile)) {
            $fi = New-Object System.IO.FileInfo($job.RunLogFile)
            if ($fi.Length -gt $job.LastSize) {
                $fs = New-Object System.IO.FileStream($job.RunLogFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
                try {
                    $fs.Seek($job.LastSize, [System.IO.SeekOrigin]::Begin) | Out-Null
                    $sr = New-Object System.IO.StreamReader($fs)
                    while (-not $sr.EndOfStream) { Parse-JobLogLine $job ($sr.ReadLine()) }
                    $job.LastSize = $fs.Position
                    $sr.Close()
                } finally {
                    $fs.Close()
                }
            }
        }
    } catch {}
}

function Complete-ProfileJob($job) {
    if (-not $job) { return 0 }
    if ($job.PSObject.Properties['Completed'] -and [bool]$job.Completed) { return 0 }
    if (-not $job.PSObject.Properties['Completing']) { $job | Add-Member -NotePropertyName Completing -NotePropertyValue $true -Force }
    else { $job.Completing = $true }
    Drain-JobLogStream $job
    if ($job.Stopwatch) { $job.Stopwatch.Stop() }

    $exitCode = if ($job.Process) { [int]$job.Process.ExitCode } else { 0 }
    $procFailed = ($exitCode -notin @(0, 1, 9))
    if ($procFailed -and $job.Failed -eq 0 -and -not $job.StoppedByUser -and -not $job.AuthExpired -and -not $job.QuotaReached) {
        $job.EventStore.AddEvent((Get-Date -Format "HH:mm:ss"), "FAILED", "(Process Exit)", 0, "", "Transfer process exited with code $exitCode", "")
        Append-JobRawLine $job "[FAILED]  Transfer process exited with code $exitCode"
        $job.Failed++
    }
    $job.EventStore.CloseStreams()
    $finalStatus = if ($job.AuthExpired) { "Auth Expired" } elseif ($job.QuotaReached) { "Error" } elseif ($job.StoppedByUser) { "Aborted" } elseif ($job.Failed -gt 0 -or $procFailed) { "Error" } else { "Completed" }

    $p = $job.Profile
    $cumCopied = [long]$p.CumulativeCopied + $job.Copied
    $cumBytes = [long]$p.CumulativeBytes + $job.EventStore.TotalBytesCopied
    $durStr = if ($job.Stopwatch) { $job.Stopwatch.Elapsed.ToString("hh\:mm\:ss") } else { "00:00:00" }

    $summaryLines = @(
        "================================================="
        "TRANSFER COMPLETE - SUMMARY"
        "================================================="
        "Profile:          $($p.Name) [$($p.Group)]"
        "Sync Mode:        $(Get-SyncModeLabel $p.SyncMode)"
        "Status:           $finalStatus (Exit Code: $exitCode)"
        "Engine:           $($job.Plan.EngineLabel)"
        "Duration:         $durStr | Avg Speed: $($job.LastSpeed)"
        "Session Data:     $([DataTransferTool.TransferEventStore]::FormatBytes($job.EventStore.TotalBytesCopied))"
        "Copied: $($job.Copied) (Cum: $cumCopied) | Skipped: $($job.Skipped) | Deleted: $($job.Deleted) | Failed: $($job.Failed)"
        "HTML Report:      $($job.HtmlLogPath)"
        "CSV Event Log:    $($job.CsvLogPath)"
        "================================================="
    )
    $alreadySummarized = ($job.PSObject.Properties['SummaryWritten'] -and [bool]$job.SummaryWritten)
    if (-not $alreadySummarized) {
        if (-not $job.PSObject.Properties['SummaryWritten']) { $job | Add-Member -NotePropertyName SummaryWritten -NotePropertyValue $true -Force }
        else { $job.SummaryWritten = $true }
        foreach ($sl in $summaryLines) { Append-JobRawLine $job $sl }
        try { [System.IO.File]::AppendAllText($job.LogPath, ("`r`n" + ($summaryLines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding $false)) } catch {}
    }

    $effSkipped = [long]$job.Skipped
    if ($job.PSObject.Properties['StatsChecks'] -and [long]$job.StatsChecks -gt 0) {
        $chkSkp = [math]::Max([long]0, ([long]$job.StatsChecks - [long]$job.Copied - [long]$job.Failed))
        if ($chkSkp -gt $effSkipped) { $effSkipped = $chkSkp }
    }
    try {
        Write-HtmlAuditReport -HtmlPath $job.HtmlLogPath -CsvPath $job.CsvLogPath -TxtPath $job.LogPath -TaskName $p.Name -Status $finalStatus -EngineName $job.Plan.EngineLabel -SourceDesc (Format-ProfileEndpoint $p $true) -DestDesc (Format-ProfileEndpoint $p $false) -DurationStr $durStr -AvgSpeed $job.LastSpeed -ExitCode $exitCode -ResumeCount $job.ResumeCount -TotalSourceItems ([math]::Max($job.TotalItems, ($cumCopied + $effSkipped + $job.Failed))) -CopiedCount $cumCopied -SkippedCount $effSkipped -FailedCount $job.Failed -TotalBytesCopied $cumBytes -Store $job.EventStore -RunType $(if ($job.PSObject.Properties['RunType']) { $job.RunType } else { "Full Run" })
    } catch {
        $htmlWarn = "[WARN]    HTML report generation failed: $($_.Exception.Message) (Full CSV event log preserved at: $($job.CsvLogPath))"
        try { Append-JobRawLine $job $htmlWarn } catch {}
        try { [System.IO.File]::AppendAllText($job.LogPath, ("$htmlWarn`r`n"), (New-Object System.Text.UTF8Encoding $false)) } catch {}
    }

    $p.Status = $finalStatus
    $p.LastEngineUsed = if ($job.Plan -and $job.Plan.UseGCloud) { "gcloud" } else { "Rclone" }
    $p.CompleteDate = (Get-Date -Format "MM/dd/yyyy HH:mm")
    $p.LogData = ($summaryLines -join "`r`n")
    $p.FailedCount = [int]$job.Failed
    $p.TotalSourceItems = [math]::Max([long]$p.TotalSourceItems, ($job.Copied + $job.Skipped + $job.Failed))
    $p.CumulativeCopied = $cumCopied
    $p.CumulativeBytes = $cumBytes
    if ($p.SyncMode -eq "TwoWaySync" -and $finalStatus -eq "Completed") { $p.BisyncInitialized = $true }
    try { Save-Tasks } catch {}

    # Clean temp artifacts (use .NET File APIs to handle 8.3 short %TEMP% paths cleanly)
    foreach ($tf in @($job.RunLogFile, $job.Plan.BatFile, $job.Plan.ExcludeFile, $job.RetryTempFile)) {
        try { if ($tf -and [System.IO.File]::Exists($tf)) { [System.IO.File]::Delete($tf) } } catch {}
    }
    if (-not $job.PSObject.Properties['Completed']) { $job | Add-Member -NotePropertyName Completed -NotePropertyValue $true -Force }
    else { $job.Completed = $true }
    try { $Global:ActiveJobs.Remove($p.Id) } catch {}

    if (-not $job.IsHeadless) {
        Sync-TasksToUI
        if ($Global:SelectedProfileId -eq $p.Id) { Select-ProfileInBottomPane $p.Id }
        if (-not $Form.Visible -or $Form.WindowState -eq [System.Windows.Forms.FormWindowState]::Minimized) {
            $tipIcon = if ($finalStatus -eq "Completed") { [System.Windows.Forms.ToolTipIcon]::Info } else { [System.Windows.Forms.ToolTipIcon]::Warning }
            try { $TrayIcon.ShowBalloonTip(3500, "Transfer $finalStatus - $($p.Name)", "Copied: $($job.Copied) | Skipped: $($job.Skipped) | Failed: $($job.Failed)", $tipIcon) } catch {}
        }

        if ($job.AuthExpired) {
            $ans = [System.Windows.Forms.MessageBox]::Show("Authentication expired mid-transfer for '$($p.Name)'. Open Modify Profile to re-authenticate?", "Session Expired", "YesNo", "Warning")
            if ($ans -eq "Yes") { Show-ProfileEditor $p.Id $false }
        } elseif ($Global:AppSettings.AutoResumeOnQuotaOrNet -and ($job.QuotaReached -or ($procFailed -and -not $job.StoppedByUser)) -and ($job.ResumeCount -lt [int]$Global:AppSettings.AutoResumeMaxAttempts)) {
            if ($job.QuotaReached -and $Global:AppSettings.TransferThreads -gt 1) {
                $Global:AppSettings.TransferThreads = [math]::Max(1, ([int]$Global:AppSettings.TransferThreads - 1))
                Save-Settings
            }
            $LblStatusRight.Text = "Auto-Resume cooldown (120s) for $($p.Name)..."
            $cdTimer = New-Object System.Windows.Forms.Timer; $cdTimer.Interval = 120000; $cdTimer.Tag = $p.Id
            $cdTimer.Add_Tick({
                param($s, $e)
                $s.Stop(); $pidToRun = [string]$s.Tag; $s.Dispose()
                $LblStatusRight.Text = "Ready"
                if (-not $Global:IsShuttingDown) { Start-ProfileJob $pidToRun $false $true }
            })
            $cdTimer.Start()
            return $exitCode
        }
        Start-NextQueuedProfileIfIdle
    }
    return $exitCode
}

# --- SIMULATED RUN (LIVE STATUS & DIFFERENCES PREVIEW WINDOW) ---
function Show-SimulatedRunDialog([string]$profileId) {
    $p = Get-ProfileById $profileId
    if (-not $p) { return }
    [void](Ensure-ProfileSchema $p)
    if (-not (Test-ProfileEndpointsReady $p $false)) { return }

    $runLog = [System.IO.Path]::GetFullPath((Join-Path $env:TEMP "dryrun_$([guid]::NewGuid().ToString('N')).log"))
    [System.IO.File]::WriteAllText($runLog, "", (New-Object System.Text.UTF8Encoding $false))
    $plan = Build-ProfileCommandPlan -Profile $p -DryRun $true -RetryFailedFile "" -RunLogFile $runLog -IsResumeRun $false
    if (-not (Ensure-ProfileAdcForBridge $p $plan.UseGCloud $false)) {
        foreach ($tf in @($runLog, $plan.BatFile, $plan.ExcludeFile)) { try { if ($tf -and [System.IO.File]::Exists($tf)) { [System.IO.File]::Delete($tf) } } catch {} }
        return
    }

    $dryStore = New-Object DataTransferTool.TransferEventStore(10000, 10000)
    $dryJob = [PSCustomObject]@{
        Profile = $p; Process = $null; Plan = $plan; RunLogFile = $runLog; LastSize = [long]0
        EventStore = $dryStore; RawTailLines = (New-Object System.Collections.ArrayList)
        IsPaused = $false; IsDryRun = $true; IsHeadless = $true; StoppedByUser = $false; AuthExpired = $false; QuotaReached = $false
        Copied = [long]0; Skipped = [long]0; Failed = [long]0; Deleted = [long]0; TotalItems = [long]0
        StatsChecks = [long]0; StatsTotalChecks = [long]0; CheckingItems = @()
        BytesTransferred = [long]0; TotalBytes = [long]0; StatsTransfers = [long]0; StatsTotalTransfers = [long]0; EtaSeconds = [long]-1
        ActiveTransfers = @(); LastSpeed = ""
    }

    $pInfo = New-Object System.Diagnostics.ProcessStartInfo
    $pInfo.FileName = "cmd.exe"; $pInfo.Arguments = "/c `"$($plan.BatFile)`""; $pInfo.UseShellExecute = $false; $pInfo.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($pInfo)
    $dryJob.Process = $proc
    $drySw = [System.Diagnostics.Stopwatch]::StartNew()
    $dryState = [PSCustomObject]@{ Finished = $false; Cancelled = $false; Cleaned = $false }

    # Open Live Differences Preview Modal immediately (non-blocking)
    $DF = New-Object System.Windows.Forms.Form
    $DF.Text = "Simulated Run (Live Scan & Differences Preview) - $($p.Name) [$(Get-SyncModeLabel $p.SyncMode)]"
    $DF.Size = New-Object System.Drawing.Size(1140, 680); $DF.MinimumSize = New-Object System.Drawing.Size(900, 520); $DF.StartPosition = "CenterParent"
    $DF.BackColor = $Form.BackColor; $DF.ForeColor = $Form.ForeColor
    if ($Form.Icon) { $DF.Icon = $Form.Icon }

    $pTopD = New-Object System.Windows.Forms.Panel; $pTopD.Dock = "Top"; $pTopD.Height = 112; $DF.Controls.Add($pTopD)
    $lblKpi = New-Object System.Windows.Forms.Label; $lblKpi.Font = $BoldFont; $lblKpi.Location = New-Object System.Drawing.Point(12, 8); $lblKpi.Size = New-Object System.Drawing.Size(1100, 20); $lblKpi.Anchor = "Top, Left, Right"; $lblKpi.AutoEllipsis = $true
    $lblKpi.Text = "SCANNING...  |  Elapsed: 00:00:00  |  Checked/Matched: 0  |  Missing/To Copy: 0 (0 B)  |  Delete: 0  |  Errors: 0  |  Exclusions: $($plan.ExclusionRuleCount) rules"
    $pTopD.Controls.Add($lblKpi)

    $prgScan = New-Object System.Windows.Forms.ProgressBar
    $prgScan.Location = New-Object System.Drawing.Point(12, 32); $prgScan.Size = New-Object System.Drawing.Size(1100, 16); $prgScan.Anchor = "Top, Left, Right"
    $prgScan.Style = [System.Windows.Forms.ProgressBarStyle]::Marquee; $prgScan.MarqueeAnimationSpeed = 28
    $pTopD.Controls.Add($prgScan)

    $lblLiveCheck = New-Object System.Windows.Forms.Label
    $lblLiveCheck.Font = New-Object System.Drawing.Font("Consolas", 8.5, [System.Drawing.FontStyle]::Bold)
    $lblLiveCheck.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::DeepSkyBlue } else { [System.Drawing.Color]::RoyalBlue }
    $lblLiveCheck.Location = New-Object System.Drawing.Point(12, 54); $lblLiveCheck.Size = New-Object System.Drawing.Size(1100, 20); $lblLiveCheck.Anchor = "Top, Left, Right"; $lblLiveCheck.AutoEllipsis = $true
    $lblLiveCheck.Text = "Initializing scan: comparing Source ($(Format-ProfileEndpoint $p $true)) against Destination ($(Format-ProfileEndpoint $p $false))..."
    $pTopD.Controls.Add($lblLiveCheck)

    $chkDC = New-Object System.Windows.Forms.CheckBox; $chkDC.Text = "Copy/Update"; $chkDC.Checked = $true; $chkDC.AutoSize = $true; $chkDC.Location = New-Object System.Drawing.Point(12, 82); $pTopD.Controls.Add($chkDC)
    $chkDD = New-Object System.Windows.Forms.CheckBox; $chkDD.Text = "Delete/Error"; $chkDD.Checked = $true; $chkDD.AutoSize = $true; $chkDD.Location = New-Object System.Drawing.Point(116, 82); $pTopD.Controls.Add($chkDD)
    $chkDS = New-Object System.Windows.Forms.CheckBox; $chkDS.Text = "Skipped"; $chkDS.Checked = $false; $chkDS.AutoSize = $true; $chkDS.Location = New-Object System.Drawing.Point(222, 82); $pTopD.Controls.Add($chkDS)
    $txtDSearch = New-Object System.Windows.Forms.TextBox; $txtDSearch.Location = New-Object System.Drawing.Point(310, 80); $txtDSearch.Size = New-Object System.Drawing.Size(260, 22); $txtDSearch.BorderStyle = "FixedSingle"; $txtDSearch.BackColor = $TxtProfileSearch.BackColor; $txtDSearch.ForeColor = $TxtProfileSearch.ForeColor; $pTopD.Controls.Add($txtDSearch)
    $btnErrOnly = New-Object System.Windows.Forms.Button; $btnErrOnly.Text = "Errors Only (0)"; $btnErrOnly.Location = New-Object System.Drawing.Point(580, 79); $btnErrOnly.Size = New-Object System.Drawing.Size(128, 24); Set-FlatButton $btnErrOnly; $pTopD.Controls.Add($btnErrOnly)
    $lblDShowing = New-Object System.Windows.Forms.Label; $lblDShowing.Text = "Showing: 0 planned items"; $lblDShowing.AutoSize = $true; $lblDShowing.Location = New-Object System.Drawing.Point(720, 84); $pTopD.Controls.Add($lblDShowing)

    $pBotD = New-Object System.Windows.Forms.Panel; $pBotD.Dock = "Bottom"; $pBotD.Height = 46; $DF.Controls.Add($pBotD)
    $btnCancelScan = New-Object System.Windows.Forms.Button; $btnCancelScan.Text = "Cancel Scan"; $btnCancelScan.Font = $BoldFont; $btnCancelScan.Size = New-Object System.Drawing.Size(115, 30); $btnCancelScan.Location = New-Object System.Drawing.Point(12, 8); $btnCancelScan.Anchor = "Top, Left"; $btnCancelScan.FlatStyle = "Flat"; $btnCancelScan.FlatAppearance.BorderSize = 0; $btnCancelScan.BackColor = "IndianRed"; $btnCancelScan.ForeColor = "White"; $pBotD.Controls.Add($btnCancelScan)
    $btnProceed = New-Object System.Windows.Forms.Button; $btnProceed.Text = "Proceed && Run Now"; $btnProceed.Font = $BoldFont; $btnProceed.Size = New-Object System.Drawing.Size(155, 30); $btnProceed.Location = New-Object System.Drawing.Point(860, 8); $btnProceed.Anchor = "Top, Right"; $btnProceed.FlatStyle = "Flat"; $btnProceed.FlatAppearance.BorderSize = 0; $btnProceed.BackColor = "MediumSeaGreen"; $btnProceed.ForeColor = "Black"; $btnProceed.Enabled = $false; $pBotD.Controls.Add($btnProceed)
    $btnDClose = New-Object System.Windows.Forms.Button; $btnDClose.Text = "Close"; $btnDClose.Size = New-Object System.Drawing.Size(90, 30); $btnDClose.Location = New-Object System.Drawing.Point(1024, 8); $btnDClose.Anchor = "Top, Right"; Set-FlatButton $btnDClose; $pBotD.Controls.Add($btnDClose)

    $dgvDiff = New-Object System.Windows.Forms.DataGridView
    $dgvDiff.Dock = "Fill"; $dgvDiff.VirtualMode = $true; $dgvDiff.ReadOnly = $true; $dgvDiff.AllowUserToAddRows = $false; $dgvDiff.RowHeadersVisible = $false; $dgvDiff.SelectionMode = "FullRowSelect"; $dgvDiff.RowTemplate.Height = 20; $dgvDiff.Font = New-Object System.Drawing.Font("Consolas", 8.5)
    $dgvDiff.BackgroundColor = $DgvDetails.BackgroundColor; $dgvDiff.DefaultCellStyle.BackColor = $DgvDetails.DefaultCellStyle.BackColor; $dgvDiff.DefaultCellStyle.ForeColor = $DgvDetails.DefaultCellStyle.ForeColor
    $dgvDiff.EnableHeadersVisualStyles = $false; $dgvDiff.ColumnHeadersDefaultCellStyle.BackColor = $DgvDetails.ColumnHeadersDefaultCellStyle.BackColor; $dgvDiff.ColumnHeadersDefaultCellStyle.ForeColor = $DgvDetails.ColumnHeadersDefaultCellStyle.ForeColor
    [DataTransferTool.TransferEventStore]::EnableDoubleBuffer($dgvDiff)
    $dgvDiff.ShowCellToolTips = $true
    $dc1 = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $dc1.HeaderText = "Planned Action"; $dc1.Width = 115
    $dc2 = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $dc2.HeaderText = "File / Object (Full Source Path)"; $dc2.Width = 620
    $dc3 = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $dc3.HeaderText = "Size"; $dc3.Width = 85
    $dc4 = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $dc4.HeaderText = "Details"; $dc4.AutoSizeMode = "Fill"
    foreach ($c in @($dc1, $dc2, $dc3, $dc4)) { [void]$dgvDiff.Columns.Add($c) }
    $DF.Controls.Add($dgvDiff); $dgvDiff.BringToFront()

    $script:DiffView = $dryStore.BuildFilteredView($true, $false, $true, "")
    $dgvDiff.RowCount = $script:DiffView.Count
    $refreshDiff = {
        $script:DiffView = $dryStore.BuildFilteredView($chkDC.Checked, $chkDS.Checked, $chkDD.Checked, $txtDSearch.Text.Trim())
        $dgvDiff.RowCount = $script:DiffView.Count
        $lblDShowing.Text = "Showing: $($script:DiffView.Count) planned items"
        $dgvDiff.Invalidate()
    }
    $chkDC.Add_CheckedChanged($refreshDiff); $chkDD.Add_CheckedChanged($refreshDiff); $chkDS.Add_CheckedChanged($refreshDiff); $txtDSearch.Add_TextChanged($refreshDiff)
    $btnErrOnly.Add_Click({
        if (-not $chkDC.Checked -and -not $chkDS.Checked -and $chkDD.Checked) {
            $chkDC.Checked = $true; $chkDD.Checked = $true; $chkDS.Checked = $false
        } else {
            $chkDC.Checked = $false; $chkDS.Checked = $false; $chkDD.Checked = $true
        }
        & $refreshDiff
    })
    $dgvDiff.Add_CellValueNeeded({
        param($s, $e)
        if ($e.RowIndex -lt 0 -or $e.RowIndex -ge $script:DiffView.Count) { return }
        $ev = $script:DiffView[$e.RowIndex]
        switch ($e.ColumnIndex) {
            0 { $e.Value = if ($ev.Status -eq "COPIED") { "COPY / UPDATE" } elseif ($ev.Status -eq "WARNING") { "DELETE" } elseif ($ev.Status -eq "SKIPPED") { "SKIP" } else { $ev.Status } }
            1 { $e.Value = Format-FullSourcePath $p $ev.File }
            2 { $e.Value = $ev.SizeHuman }
            3 { $e.Value = $ev.Reason }
        }
    })
    $dgvDiff.Add_CellFormatting({
        param($s, $e)
        if ($e.ColumnIndex -eq 0 -and $e.Value) {
            $v = [string]$e.Value
            if ($v -eq "COPY / UPDATE") { $e.CellStyle.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightGreen } else { [System.Drawing.Color]::DarkGreen } }
            elseif ($v -eq "DELETE") { $e.CellStyle.ForeColor = [System.Drawing.Color]::DarkOrange }
            elseif ($v -eq "FAILED") { $e.CellStyle.ForeColor = if ($Global:AppSettings.IsDarkMode) { [System.Drawing.Color]::LightCoral } else { [System.Drawing.Color]::Firebrick } }
        }
    })

    $cleanupDryTemp = {
        if (-not $dryState.Cleaned) {
            $dryState.Cleaned = $true
            foreach ($tf in @($runLog, $plan.BatFile, $plan.ExcludeFile)) {
                try { if ($tf -and [System.IO.File]::Exists($tf)) { [System.IO.File]::Delete($tf) } } catch {}
            }
        }
    }
    $killDryProc = {
        try {
            if ($proc -and -not $proc.HasExited) {
                Start-Process "taskkill.exe" -ArgumentList "/PID $($proc.Id) /T /F" -WindowStyle Hidden -Wait
            }
        } catch {}
    }

    $dryTimer = New-Object System.Windows.Forms.Timer
    $dryTimer.Interval = 150
    $dryTimer.Add_Tick({
        Drain-JobLogStream $dryJob
        $estBytes = [DataTransferTool.TransferEventStore]::FormatBytes($dryStore.TotalBytesCopied)
        $matchedSkip = [math]::Max($dryJob.Skipped, $dryJob.StatsChecks)
        $elStr = $drySw.Elapsed.ToString("hh\:mm\:ss")
        $btnErrOnly.Text = "Errors Only ($($dryJob.Failed))"

        if ($dryStore.Dirty) {
            & $refreshDiff
            $dryStore.Dirty = $false
        }

        if ($proc.HasExited) {
            $dryTimer.Stop()
            $drySw.Stop()
            Drain-JobLogStream $dryJob
            if ($dryStore.Dirty) { & $refreshDiff; $dryStore.Dirty = $false }
            & $cleanupDryTemp
            $dryState.Finished = $true

            $estBytes = [DataTransferTool.TransferEventStore]::FormatBytes($dryStore.TotalBytesCopied)
            $matchedSkip = [math]::Max($dryJob.Skipped, $dryJob.StatsChecks)
            $elStr = $drySw.Elapsed.ToString("hh\:mm\:ss")
            $prgScan.Style = [System.Windows.Forms.ProgressBarStyle]::Continuous
            $prgScan.Maximum = 100
            $btnCancelScan.Visible = $false

            if ($dryState.Cancelled) {
                $prgScan.Value = 0
                $lblKpi.Text = "SCAN CANCELLED ($elStr)  |  Checked/Matched: $matchedSkip  |  Missing/To Copy: $($dryJob.Copied) ($estBytes)  |  Delete: $($dryJob.Deleted)  |  Errors: $($dryJob.Failed)"
                $lblLiveCheck.Text = "Simulated scan was cancelled by user."
                $btnProceed.Enabled = $false
            } else {
                $prgScan.Value = 100
                $lblKpi.Text = "SCAN COMPLETE ($elStr)  |  Checked/Matched: $matchedSkip  |  Missing/To Copy: $($dryJob.Copied) ($estBytes)  |  Delete: $($dryJob.Deleted)  |  Errors: $($dryJob.Failed)  |  Exclusions: $($plan.ExclusionRuleCount) rules"
                if ($dryJob.Copied -eq 0 -and $dryJob.Deleted -eq 0 -and $dryJob.Failed -eq 0) {
                    $lblLiveCheck.Text = "Source and Destination are in sync! ($matchedSkip files verified unchanged; 0 files need to be copied.)"
                } else {
                    $lblLiveCheck.Text = "Comparison complete: $($dryJob.Copied) file(s) missing or modified ($estBytes), $($dryJob.Deleted) to delete, $matchedSkip matched/unchanged."
                }
                $btnProceed.Enabled = $true
            }
            $LblStatusRight.Text = "Ready"
        } else {
            $lblKpi.Text = "SCANNING... ($elStr)  |  Checked/Matched: $matchedSkip  |  Missing/To Copy: $($dryJob.Copied) ($estBytes)  |  Delete: $($dryJob.Deleted)  |  Errors: $($dryJob.Failed)  |  Exclusions: $($plan.ExclusionRuleCount) rules"
            if ($dryJob.CheckingItems -and $dryJob.CheckingItems.Count -gt 0) {
                $chkPreview = ($dryJob.CheckingItems | Select-Object -First 2) -join "  |  "
                $lblLiveCheck.Text = "Comparing: $chkPreview"
            } elseif ($script:DiffView -and $script:DiffView.Count -gt 0) {
                $lastEv = $script:DiffView[$script:DiffView.Count - 1]
                $dispPath = Format-FullSourcePath $p $lastEv.File
                if ($dispPath -match '^\([^)]+\)$') {
                    $lblLiveCheck.Text = "Encountered $($dryJob.Failed) IO/access error(s) - click 'Errors Only ($($dryJob.Failed))' to inspect details"
                } else {
                    $lblLiveCheck.Text = "Latest difference: $dispPath"
                }
            } else {
                $lblLiveCheck.Text = "Scanning Source & Destination directory trees (--fast-list)... Elapsed: $elStr  |  Checked/Matched: $matchedSkip"
            }
        }
    })

    $btnCancelScan.Add_Click({
        $dryState.Cancelled = $true
        $btnCancelScan.Enabled = $false
        $lblLiveCheck.Text = "Cancelling scan..."
        & $killDryProc
    })
    $btnProceed.Add_Click({ $DF.DialogResult = "OK"; $DF.Close() })
    $btnDClose.Add_Click({ $DF.DialogResult = "Cancel"; $DF.Close() })
    $DF.Add_FormClosing({
        $dryTimer.Stop()
        if (-not $dryState.Finished) {
            $dryState.Cancelled = $true
            & $killDryProc
            & $cleanupDryTemp
        }
        $dryTimer.Dispose()
        $LblStatusRight.Text = "Ready"
    })

    $LblStatusRight.Text = "Running Live Simulated Preview (--dry-run) for '$($p.Name)'..."
    $dryTimer.Start()
    if ($DF.ShowDialog($Form) -eq "OK" -and -not $dryState.Cancelled) {
        Start-ProfileJob $profileId $false $true
    }
}

function Format-EtaSeconds([long]$sec) {
    if ($sec -lt 0) { return "" }
    $ts = [TimeSpan]::FromSeconds($sec)
    if ($ts.TotalHours -ge 1) { return ("{0}h {1}m" -f [int][math]::Floor($ts.TotalHours), $ts.Minutes) }
    if ($ts.TotalMinutes -ge 1) { return ("{0}m {1}s" -f $ts.Minutes, $ts.Seconds) }
    return ("{0}s" -f $ts.Seconds)
}

function Get-JobProgressMetrics($job) {
    $inFlightCnt = if ($job.ActiveTransfers) { $job.ActiveTransfers.Count } else { 0 }
    if ($job.StatsTotalTransfers -gt 0) {
        $done = [math]::Max([long]$job.Copied, [long]$job.StatsTransfers)
        $totItems = [math]::Max([long]$job.StatsTotalTransfers, ($done + $inFlightCnt))
    } else {
        $done = $job.Copied + $job.Skipped + $job.Failed
        $totItems = [math]::Max($job.TotalItems, ($done + $inFlightCnt))
    }
    if ($job.TotalBytes -gt 0 -and $job.BytesTransferred -lt $job.TotalBytes -and $done -ge $totItems) {
        $totItems = $done + [math]::Max(1, $inFlightCnt)
    }
    $pct = -1
    if ($job.TotalBytes -gt 0) {
        $pct = [math]::Round(($job.BytesTransferred / $job.TotalBytes) * 100)
    } elseif ($totItems -gt 0) {
        $pct = [math]::Round(($done / $totItems) * 100)
    }
    # Never show 100% while the transfer process is still running
    if ($pct -ge 100) { $pct = 99 }
    if ($pct -lt 0) { $pct = 0 }

    $chkCnt = if ($job.PSObject.Properties['StatsChecks']) { [long]$job.StatsChecks } else { 0 }
    $chkTot = if ($job.PSObject.Properties['StatsTotalChecks']) { [long]$job.StatsTotalChecks } else { 0 }
    $isScanning = (-not $job.IsPaused -and $job.Copied -eq 0 -and $job.BytesTransferred -eq 0 -and ($null -eq $job.ActiveTransfers -or $job.ActiveTransfers.Count -eq 0))
    $scanPct = if ($chkTot -gt 0) { [math]::Min(99, [math]::Max(0, [int][math]::Round(($chkCnt / $chkTot) * 100))) } else { -1 }
    $elStr = if ($job.PSObject.Properties['Stopwatch'] -and $job.Stopwatch) { $job.Stopwatch.Elapsed.ToString("hh\:mm\:ss") } else { "00:00:00" }

    $etaStr = if ($job.EtaSeconds -ge 0) { " | ETA " + (Format-EtaSeconds $job.EtaSeconds) } else { "" }
    $spdStr = if ($job.LastSpeed -and $job.LastSpeed -ne "N/A") { " | $($job.LastSpeed)" } else { "" }
    $gridTxt = if ($isScanning) {
        if ($scanPct -ge 0) { "Scanning $scanPct% ($chkCnt/$chkTot)" } elseif ($chkCnt -gt 0) { "Scanning ($chkCnt checked)" } else { "Scanning ($elStr)" }
    } elseif ($job.TotalBytes -gt 0 -or $totItems -gt 0) { "$pct%$spdStr$etaStr" } else { "$done files$spdStr" }
    $bytesInfo = if ($job.TotalBytes -gt 0) { " ($([DataTransferTool.TransferEventStore]::FormatBytes($job.BytesTransferred)) / $([DataTransferTool.TransferEventStore]::FormatBytes($job.TotalBytes)))" } else { "" }
    $itemLabel = if ($isScanning) {
        if ($chkTot -gt 0) { "Scanning: $chkCnt of $chkTot checked ($elStr)" } elseif ($chkCnt -gt 0) { "Scanning: $chkCnt checked ($elStr)" } else { "Scanning directories... ($elStr)" }
    } elseif ($totItems -gt 0) { "Item(s): $done of $totItems$bytesInfo" } else { "Item(s) Processed: $done$bytesInfo" }
    $progText = if ($isScanning) {
        if ($scanPct -ge 0) { "Scanning ($($job.Profile.Name)): $scanPct% ($chkCnt/$chkTot)" } elseif ($chkCnt -gt 0) { "Scanning ($($job.Profile.Name)): $chkCnt checked" } else { "Scanning ($($job.Profile.Name))... ($elStr)" }
    } elseif ($job.TotalBytes -gt 0 -or $totItems -gt 0) { "Progress ($($job.Profile.Name)): $pct%$etaStr" } else { "Running ($($job.Profile.Name)): $($job.LastSpeed)" }
    return [PSCustomObject]@{ Percent = $pct; HasTotal = ($job.TotalBytes -gt 0 -or $totItems -gt 0); IsScanning = $isScanning; ScanPct = $scanPct; ScanChecks = $chkCnt; ScanTotalChecks = $chkTot; GridText = $gridTxt; ItemLabel = $itemLabel; ProgressText = $progText; EtaText = $etaStr }
}

# --- NON-BLOCKING 100ms JOB TIMER ---
$Global:InJobTimerTick = $false
$Global:JobTimer = New-Object System.Windows.Forms.Timer
$Global:JobTimer.Interval = 100
$Global:JobTimer.Add_Tick({
    if ($Global:InJobTimerTick) { return }
    $Global:InJobTimerTick = $true
    try {
        if ($Global:ActiveJobs.Count -eq 0) {
            $Global:JobTimer.Stop()
            return
        }
        $completedJobs = @()
        $anyProgressChanged = $false
        foreach ($pidKey in @($Global:ActiveJobs.Keys)) {
            $job = $Global:ActiveJobs[$pidKey]
            if (-not $job) { continue }
            if ($job.PSObject.Properties['Completing'] -and [bool]$job.Completing) { continue }
            if ($job.PSObject.Properties['Completed'] -and [bool]$job.Completed) {
                try { $Global:ActiveJobs.Remove($pidKey) } catch {}
                continue
            }
            if (-not $job.IsPaused) {
                Drain-JobLogStream $job
                if ($job.Process -and $job.Process.HasExited) {
                    if (-not $job.PSObject.Properties['Completing']) { $job | Add-Member -NotePropertyName Completing -NotePropertyValue $true -Force }
                    else { $job.Completing = $true }
                    $completedJobs += $job
                    continue
                }
                if ($job.UiRefreshSw.ElapsedMilliseconds -ge 500) {
                    $anyProgressChanged = $true
                    if ($Global:SelectedProfileId -eq $pidKey) {
                        $Global:ActiveStoreRef = $job.EventStore
                        $pm = Get-JobProgressMetrics $job
                        if ($job.EventStore.Dirty -or $pm.IsScanning) { Refresh-DetailsGrid (-not $pm.IsScanning) }
                        if ($pm.IsScanning) {
                            if ($pm.ScanPct -ge 0) {
                                $PrgTotal.Style = "Continuous"; $PrgTotal.Value = $pm.ScanPct
                            } else {
                                $PrgTotal.Style = "Marquee"; $PrgTotal.MarqueeAnimationSpeed = 28
                            }
                            $LblProgress.Text = $pm.ProgressText
                        } elseif ($pm.HasTotal) {
                            $PrgTotal.Style = "Continuous"; $PrgTotal.Value = $pm.Percent
                            $LblProgress.Text = $pm.ProgressText
                        } else {
                            $PrgTotal.Style = "Marquee"; $PrgTotal.MarqueeAnimationSpeed = 28
                            $LblProgress.Text = $pm.ProgressText
                        }
                        $LblFolderCount.Text = $pm.ItemLabel
                    }
                    $job.UiRefreshSw.Restart()
                }
            }
        }
        if ($anyProgressChanged) {
            foreach ($row in $DgvProfiles.Rows) {
                $rid = [string]$row.Tag
                if ($Global:ActiveJobs.ContainsKey($rid)) {
                    $j = $Global:ActiveJobs[$rid]
                    $row.Cells[3].Value = if ($j.IsPaused) { "Paused" } else { "Running" }
                    $pmRow = Get-JobProgressMetrics $j
                    $row.Cells[4].Value = if ($j.IsPaused) { "$($pmRow.Percent)% (Paused)" } else { $pmRow.GridText }
                }
            }
        }
        foreach ($cj in $completedJobs) {
            try {
                [void](Complete-ProfileJob $cj)
            } catch {
                $errMsg = "[ERROR]   Job finalization failed for '$($cj.Profile.Name)': $($_.Exception.Message)"
                try { Append-JobRawLine $cj $errMsg } catch {}
                try { if ($cj.Profile -and $cj.Profile.Id) { $Global:ActiveJobs.Remove($cj.Profile.Id) } } catch {}
                try {
                    if ($cj.Profile) {
                        $cj.Profile.Status = "Error"
                        Save-Tasks
                    }
                    Sync-TasksToUI
                } catch {}
            }
        }
        if ($Global:ActiveJobs.Count -eq 0) {
            $Global:JobTimer.Stop()
        }
    } finally {
        $Global:InJobTimerTick = $false
    }
})

# --- HEADLESS CLI RUNNER (-RunProfile "<Name>") ---
function Invoke-HeadlessProfileRun([string]$profileName) {
    Load-Tasks
    $target = $Global:Tasks | Where-Object { $_.Name -ieq $profileName } | Select-Object -First 1
    if (-not $target) {
        [Console]::Error.WriteLine("ERROR: Profile '$profileName' not found in $($Global:DbPath).")
        return 2
    }
    $job = Start-ProfileJob $target.Id $false $true $true
    if (-not $job) {
        [Console]::Error.WriteLine("ERROR: Failed to start profile '$profileName' (check credentials/ADC).")
        return 3
    }
    while ($job.Process -and -not $job.Process.HasExited) {
        Drain-JobLogStream $job
        Start-Sleep -Milliseconds 150
    }
    $code = Complete-ProfileJob $job
    return $code
}

$Form.Add_FormClosing({
    param($sender, $e)
    if (-not $Global:IsShuttingDown -and $Global:ActiveJobs.Count -gt 0) {
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "Active or paused transfers are running.`r`n`r`nClick YES to minimize to System Tray, NO to abort all transfers and exit, or CANCEL to stay open.",
            "Transfers In Progress",
            [System.Windows.Forms.MessageBoxButtons]::YesNoCancel,
            [System.Windows.Forms.MessageBoxIcon]::Question
        )
        if ($ans -eq [System.Windows.Forms.DialogResult]::Yes) {
            $e.Cancel = $true
            $Form.ShowInTaskbar = $false
            $Form.Hide()
            try { $TrayIcon.ShowBalloonTip(2500, "Data Transfer Tool", "Transfers are still running in the System Tray. Double-click the tray icon to restore.", [System.Windows.Forms.ToolTipIcon]::Info) } catch {}
            return
        }
        if ($ans -ne [System.Windows.Forms.DialogResult]::No) {
            $e.Cancel = $true
            return
        }
    }
    $Global:IsShuttingDown = $true
    $Global:JobTimer.Stop()
    if ($Global:CsvLoadTimer) { $Global:CsvLoadTimer.Stop() }
    Stop-StaleRcloneAuth
    foreach ($k in @($Global:ActiveJobs.Keys)) {
        $j = $Global:ActiveJobs[$k]
        if ($j.EventStore) { $j.EventStore.CloseStreams() }
        if ($j.Process -and -not $j.Process.HasExited) {
            if ($j.IsPaused) { [void][DataTransferTool.ProcessTreeHelper]::SetTreeSuspended($j.Process.Id, $false) }
            try { Start-Process "taskkill.exe" -ArgumentList "/PID $($j.Process.Id) /T /F" -WindowStyle Hidden -Wait } catch {}
        }
    }
    if ($Global:EventStore) { $Global:EventStore.CloseStreams() }
    if ($TrayIcon) { $TrayIcon.Visible = $false; $TrayIcon.Dispose() }
    try {
        if (![string]::IsNullOrEmpty($Global:JsonTempFile) -and [System.IO.File]::Exists($Global:JsonTempFile)) { [System.IO.File]::Delete($Global:JsonTempFile) }
    } catch {}
})

if (-not [string]::IsNullOrWhiteSpace($Global:HeadlessProfileName)) {
    if ($TrayIcon) { $TrayIcon.Visible = $false; $TrayIcon.Dispose() }
    $exitCode = Invoke-HeadlessProfileRun $Global:HeadlessProfileName
    exit $exitCode
}

[System.Windows.Forms.Application]::Run($Form)
}
