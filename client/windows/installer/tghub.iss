; Установщик TG Hub для Windows (Inno Setup).
; CI кладёт содержимое flutter build windows в папку bundle рядом с этим файлом и зовёт iscc.
#define AppVer GetEnv("TGHUB_VERSION")
#if AppVer == ""
  #define AppVer "1.1.2"
#endif

[Setup]
AppName=TG Hub
AppVersion={#AppVer}
AppPublisher=TG Hub
DefaultDirName={autopf}\TG Hub
DefaultGroupName=TG Hub
DisableProgramGroupPage=yes
OutputDir=out
OutputBaseFilename=tg-hub-setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=lowest
UninstallDisplayIcon={app}\TG Hub.exe

[Languages]
Name: "ru"; MessagesFile: "compiler:Languages\Russian.isl"

[Tasks]
Name: "desktopicon"; Description: "Ярлык на рабочем столе"; GroupDescription: "Ярлыки:"

[Files]
Source: "bundle\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{group}\TG Hub"; Filename: "{app}\TG Hub.exe"
Name: "{autodesktop}\TG Hub"; Filename: "{app}\TG Hub.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\TG Hub.exe"; Description: "Запустить TG Hub"; Flags: nowait postinstall skipifsilent
