using System;
using System.IO;
using System.Linq;
using System.Windows.Forms;
using System.Diagnostics;
using System.Reflection;

class Hub {
    static string Here = AppDomain.CurrentDomain.BaseDirectory;
    static string Home = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Nomad", "LiDAR Editor");
    static void Editor() {
        string basePath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Blender Foundation");
        string blender = Directory.Exists(basePath) ? Directory.GetDirectories(basePath).OrderByDescending(s => s).Select(s => Path.Combine(s,"blender.exe")).FirstOrDefault(File.Exists) : null;
        if (blender == null) throw new FileNotFoundException("Install Blender from blender.org to run the Windows editor.");
        Process.Start(blender, "--factory-startup --python \"" + Path.Combine(Home, "editor.py") + "\"");
    }
    static void Install() {
        Directory.CreateDirectory(Home);
        string local = Path.Combine(Home,"LiDAR Editor.exe");
        File.Copy(Application.ExecutablePath,local,true);
        using(var src = Assembly.GetExecutingAssembly().GetManifestResourceStream("editor.py"))
        using(var dst = File.Create(Path.Combine(Home,"editor.py"))) src.CopyTo(dst);
        string programs = Environment.GetFolderPath(Environment.SpecialFolder.Programs);
        var type = Type.GetTypeFromProgID("WScript.Shell");
        dynamic shell = Activator.CreateInstance(type);
        dynamic link = shell.CreateShortcut(Path.Combine(programs,"LiDAR Editor.lnk"));
        link.TargetPath = local; link.Arguments = "--editor"; link.WorkingDirectory = Home; link.Save();
        Editor();
    }
    static void Safe(Action a) { try { a(); } catch(Exception e) { MessageBox.Show(e.Message,"LiDAR Studio"); } }
    [STAThread] static void Main(string[] args) {
        if(args.Contains("--editor")) { Safe(Editor); return; }
        Application.EnableVisualStyles();
        Form f = new Form { Text="Sideloader | LiDAR Studio", Width=470, Height=205, StartPosition=FormStartPosition.CenterScreen };
        var panel = new FlowLayoutPanel { Dock=DockStyle.Fill, Padding=new Padding(18), FlowDirection=FlowDirection.TopDown };
        var apple = new Button {Text="Install an iPhone or iPad IPA", Width=400, Height=45};
        apple.Click += (s,e)=>Safe(()=>Process.Start(Path.Combine(Here,"Sideloader.exe")));
        var windows = new Button {Text="Install and open Windows LiDAR Editor", Width=400, Height=45};
        windows.Click += (s,e)=>Safe(Install);
        panel.Controls.Add(apple); panel.Controls.Add(windows); f.Controls.Add(panel); Application.Run(f);
    }
}