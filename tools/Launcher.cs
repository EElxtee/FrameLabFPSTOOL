using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows.Forms;

[assembly: AssemblyTitle("FrameLab")]
[assembly: AssemblyDescription("Precision tuning for competitive gaming")]
[assembly: AssemblyProduct("FrameLab")]
[assembly: AssemblyCompany("FrameLab")]
[assembly: AssemblyCopyright("Copyright (c) 2026 FrameLab")]
[assembly: AssemblyVersion("2.0.0.0")]
[assembly: AssemblyFileVersion("2.0.0.0")]

internal static class Program
{
    [STAThread]
    private static void Main(string[] args)
    {
        string dir = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
        string script = Path.Combine(Path.Combine(dir, "app"), "FrameLab.ps1");

        if (!File.Exists(script))
        {
            MessageBox.Show(
                "FrameLab non trova i file dell'applicazione.\n\n" + script +
                "\n\nReinstalla con: irm <url> | iex",
                "FrameLab", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return;
        }

        string powershell = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.System),
            @"WindowsPowerShell\v1.0\powershell.exe");

        if (!File.Exists(powershell))
        {
            MessageBox.Show(
                "Windows PowerShell 5.1 non e disponibile su questo sistema.",
                "FrameLab", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return;
        }

        var psi = new ProcessStartInfo();
        psi.FileName = powershell;
        psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File \"" + script + "\"";
        foreach (string arg in args)
        {
            psi.Arguments += " " + arg;
        }
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.WorkingDirectory = dir;

        try
        {
            Process.Start(psi);
        }
        catch (Exception ex)
        {
            MessageBox.Show(
                "FrameLab non si avvia.\n\n" + ex.Message,
                "FrameLab", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }
}
