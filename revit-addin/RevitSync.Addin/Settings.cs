using System;
using System.IO;
using System.Text.Json;
using System.Text.RegularExpressions;
using Autodesk.Revit.Attributes;
using Autodesk.Revit.DB;
using Autodesk.Revit.UI;
using Drawing = System.Drawing;
using WinForms = System.Windows.Forms;

namespace RevitSync
{
    public class Settings
    {
        public string ServerUrl { get; set; } = "http://127.0.0.1:8787";
        public string ProjectId { get; set; } = "";
        public string ProjectName { get; set; } = "";

        private static string Path =>
            System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "RevitSync", "settings.json");

        public static Settings Load()
        {
            if (!File.Exists(Path)) return new Settings();
            return JsonSerializer.Deserialize<Settings>(File.ReadAllText(Path)) ?? new Settings();
        }

        public void Save()
        {
            Directory.CreateDirectory(System.IO.Path.GetDirectoryName(Path));
            File.WriteAllText(Path, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
        }

        /// <summary>Each named 3D view is its own headset project; Revit's default <c>{3D}</c> and per-user <c>{3D - user}</c> views keep the file's project.</summary>
        public string ResolveProjectId(Document doc, View3D view)
        {
            var baseId = string.IsNullOrWhiteSpace(ProjectId) ? ModelTitle(doc) : ProjectId;
            return Slugify(IsNamedView(view) ? baseId + "-" + view.Name : baseId);
        }

        public string ResolveProjectName(Document doc, View3D view)
        {
            var baseName = string.IsNullOrWhiteSpace(ProjectName) ? ModelTitle(doc) : ProjectName;
            return IsNamedView(view) ? baseName + " — " + view.Name : baseName;
        }

        public static bool IsNamedView(View3D view)
        {
            var name = view.Name.Trim();
            return !(name.StartsWith("{") && name.EndsWith("}"));
        }

        public static string ModelTitle(Document doc)
        {
            if (doc.IsWorkshared && !doc.IsDetached)
            {
                var central = ModelPathUtils.ConvertModelPathToUserVisiblePath(doc.GetWorksharingCentralModelPath());
                if (!string.IsNullOrEmpty(central))
                    return System.IO.Path.GetFileNameWithoutExtension(central);
            }
            return doc.Title;
        }

        public static string Slugify(string text)
        {
            var slug = Regex.Replace(text.ToLowerInvariant(), "[^a-z0-9]+", "-").Trim('-');
            if (slug.Length > 64) slug = slug.Substring(0, 64).Trim('-');
            return slug.Length == 0 ? "revit" : slug;
        }
    }

    [Transaction(TransactionMode.ReadOnly)]
    public class SettingsCommand : IExternalCommand
    {
        public Result Execute(ExternalCommandData data, ref string message, ElementSet elements)
        {
            var settings = Settings.Load();
            var doc = data.Application.ActiveUIDocument?.Document;
            using (var form = new SettingsForm(settings, doc))
            {
                if (form.ShowDialog() == WinForms.DialogResult.OK)
                {
                    settings.Save();
                }
            }
            return Result.Succeeded;
        }
    }

    internal class SettingsForm : WinForms.Form
    {
        public SettingsForm(Settings settings, Document doc)
        {
            Text = "Revit Sync settings";
            FormBorderStyle = WinForms.FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = false;
            StartPosition = WinForms.FormStartPosition.CenterParent;
            ClientSize = new Drawing.Size(460, 250);
            Font = new Drawing.Font("Segoe UI", 9f);

            var server = AddRow("Server URL", settings.ServerUrl, 15);
            var id = AddRow("Project id", settings.ProjectId, 60, (doc == null ? "" : "blank = " + Settings.Slugify(Settings.ModelTitle(doc)) + "; ") + "named 3D views add \"-view-name\"");
            var name = AddRow("Project name", settings.ProjectName, 130, (doc == null ? "" : "blank = " + Settings.ModelTitle(doc) + "; ") + "named 3D views add \" — View name\"");

            var ok = new WinForms.Button { Text = "Save", DialogResult = WinForms.DialogResult.OK, Location = new Drawing.Point(280, 210), Size = new Drawing.Size(80, 28) };
            var cancel = new WinForms.Button { Text = "Cancel", DialogResult = WinForms.DialogResult.Cancel, Location = new Drawing.Point(368, 210), Size = new Drawing.Size(80, 28) };
            ok.Click += (_, __) =>
            {
                settings.ServerUrl = server.Text.Trim().TrimEnd('/');
                settings.ProjectId = id.Text.Trim();
                settings.ProjectName = name.Text.Trim();
            };
            Controls.Add(ok);
            Controls.Add(cancel);
            AcceptButton = ok;
            CancelButton = cancel;
        }

        private WinForms.TextBox AddRow(string label, string value, int y, string hint = "")
        {
            Controls.Add(new WinForms.Label { Text = label, Location = new Drawing.Point(12, y + 4), AutoSize = true });
            var box = new WinForms.TextBox { Text = value, Location = new Drawing.Point(110, y), Size = new Drawing.Size(338, 24) };
            Controls.Add(box);
            if (hint.Length > 0)
            {
                Controls.Add(new WinForms.Label { Text = hint, Location = new Drawing.Point(110, y + 24), AutoSize = true, MaximumSize = new Drawing.Size(338, 0), ForeColor = Drawing.SystemColors.GrayText });
            }
            return box;
        }
    }
}
