using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Windows.Forms;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        bool check = args.Length == 1 && args[0] == "--check";
        string root = AppDomain.CurrentDomain.BaseDirectory;
        try
        {
            string script = Path.Combine(root, "watcher", "gui_app.ps1");
            string powershell = Path.Combine(Environment.SystemDirectory,
                "WindowsPowerShell", "v1.0", "powershell.exe");
            Require(script);
            Require(Path.Combine(root, "photocam", "PhotoCam.exe"));
            Require(Path.Combine(root, "photocam", "config.json"));
            Require(powershell);
            if (check) return 0;

            var start = new ProcessStartInfo(powershell, "-NoLogo -NoProfile -STA -File \"" + script + "\"");
            start.WorkingDirectory = root;
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            start.RedirectStandardOutput = true;
            start.RedirectStandardError = true;
            start.StandardOutputEncoding = Encoding.UTF8;
            start.StandardErrorEncoding = Encoding.UTF8;
            var lines = new StringBuilder();
            using (var process = new Process { StartInfo = start })
            {
                DataReceivedEventHandler capture = delegate(object sender, DataReceivedEventArgs e) {
                    if (e.Data == null) return;
                    lock (lines) {
                        int length = Math.Min(e.Data.Length, 4000);
                        if (lines.Length > 12000) lines.Remove(0, lines.Length - 8000);
                        lines.Append(e.Data, 0, length).AppendLine();
                    }
                };
                process.OutputDataReceived += capture;
                process.ErrorDataReceived += capture;
                if (!process.Start()) throw new InvalidOperationException("无法启动 Windows PowerShell。");
                process.BeginOutputReadLine();
                process.BeginErrorReadLine();
                process.WaitForExit();
                if (process.ExitCode == 0) return 0;
                string details = lines.ToString().Trim();
                string log = Path.Combine(root, "launcher-error.log");
                string message = "控制台启动或运行失败，退出码：" + process.ExitCode;
                try {
                    File.WriteAllText(log, message + Environment.NewLine + details, Encoding.UTF8);
                    message += "\n诊断日志：" + log;
                } catch (IOException) { }
                  catch (UnauthorizedAccessException) { }
                if (details.Length > 0) message += "\n\n" + details.Substring(0, Math.Min(450, details.Length));
                throw new InvalidOperationException(message);
            }
        }
        catch (Exception ex)
        {
            if (!check) MessageBox.Show(ex.Message, "PhotoCam AutoSuite", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }

    private static void Require(string path)
    {
        if (!File.Exists(path)) throw new FileNotFoundException("缺少文件，请解压完整发布包后再从同一目录启动：\n" + path);
    }
}
