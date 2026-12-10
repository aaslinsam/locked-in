// Opens Study Tracker in its own app window (Edge --app). Falls back to the default browser.
using System;
using System.Diagnostics;
using System.IO;

class StudyTracker {
    const string Url = "https://aaslinsam.github.io/study-tracker/app.html";
    [STAThread]
    static void Main() {
        string pf86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
        string pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        foreach (string edge in new[] { Path.Combine(pf86, @"Microsoft\Edge\Application\msedge.exe"), Path.Combine(pf, @"Microsoft\Edge\Application\msedge.exe") }) {
            if (File.Exists(edge)) {
                Process.Start(edge, "--app=" + Url + " --window-size=760,900");
                return;
            }
        }
        Process.Start(new ProcessStartInfo(Url) { UseShellExecute = true });
    }
}
