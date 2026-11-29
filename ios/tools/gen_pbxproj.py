#!/usr/bin/env python3
"""生成 JuheMusic-iOS.xcodeproj/project.pbxproj。

用确定性 UUID（md5 种子前 24 位大写十六进制）手写工程文件：
Xcode 16 模板的最小可用形态——单 App target、iPhone + iPad 通用、
Automatic 签名（Team 留空，Mac 上打开后填）。
改完源码文件清单后，重新跑本脚本即可同步工程文件。
"""
import hashlib
import os

PROJECT_DIR = os.path.expanduser("~/workspace/ios-app")
OUT = os.path.join(PROJECT_DIR, "JuheMusic-iOS.xcodeproj", "project.pbxproj")

APP = "JuheMusic-iOS"

SWIFT_SOURCES = [
    "JuheMusic-iOS/JuheMusicApp.swift",
    "JuheMusic-iOS/Models/Song.swift",
    "JuheMusic-iOS/Models/LyricLine.swift",
    "JuheMusic-iOS/Models/DownloadOptions.swift",
    "JuheMusic-iOS/Models/QueueSnapshot.swift",
    "JuheMusic-iOS/Services/SessionStore.swift",
    "JuheMusic-iOS/Services/LoginService.swift",
    "JuheMusic-iOS/Services/MusicSourceAPI.swift",
    "JuheMusic-iOS/Services/QQMusicQRSubscription.swift",
    "JuheMusic-iOS/Services/AudioSourceResolver.swift",
    "JuheMusic-iOS/Services/LyricsService.swift",
    "JuheMusic-iOS/Services/PlaybackService.swift",
    "JuheMusic-iOS/Services/QueueStore.swift",
    "JuheMusic-iOS/Services/DownloadService.swift",
    "JuheMusic-iOS/Services/RecommendationsService.swift",
    "JuheMusic-iOS/Services/QishuiClient.swift",
    "JuheMusic-iOS/ViewModels/HomeViewModel.swift",
    "JuheMusic-iOS/Views/HomeView.swift",
    "JuheMusic-iOS/Views/PlayerView.swift",
    "JuheMusic-iOS/Views/LyricsView.swift",
    "JuheMusic-iOS/Views/QueueView.swift",
    "JuheMusic-iOS/Views/DownloadsView.swift",
    "JuheMusic-iOS/Views/SettingsView.swift",
    "JuheMusic-iOS/Views/QRLoginView.swift",
    "JuheMusic-iOS/Views/NeteaseWebLoginView.swift",
    "JuheMusic-iOS/Views/DownloadOptionsSheet.swift",
]

GROUPS = {
    "Models": [p for p in SWIFT_SOURCES if "/Models/" in p],
    "Services": [p for p in SWIFT_SOURCES if "/Services/" in p],
    "ViewModels": [p for p in SWIFT_SOURCES if "/ViewModels/" in p],
    "Views": [p for p in SWIFT_SOURCES if "/Views/" in p],
}

FRAMEWORKS = ["AVFoundation", "MediaPlayer", "WebKit"]


def uid(seed):
    return hashlib.md5(seed.encode("utf-8")).hexdigest()[:24].upper()


# ---- UUID 规划（种子固定，重复生成结果不变）----
U = {
    "project": uid("project:JuheMusic-iOS"),
    "target": uid("target:JuheMusic-iOS"),
    "mainGroup": uid("group:main"),
    "appGroup": uid("group:JuheMusic-iOS"),
    "productsGroup": uid("group:Products"),
    "product": uid("file:JuheMusic-iOS.app"),
    "sourcesPhase": uid("phase:sources"),
    "frameworksPhase": uid("phase:frameworks"),
    "resourcesPhase": uid("phase:resources"),
    "projectConfigList": uid("configlist:project"),
    "targetConfigList": uid("configlist:target"),
    "projectDebug": uid("config:project:Debug"),
    "projectRelease": uid("config:project:Release"),
    "targetDebug": uid("config:target:Debug"),
    "targetRelease": uid("config:target:Release"),
    "group:Resources": uid("group:Resources"),
    "file:Info.plist": uid("file:JuheMusic-iOS/Info.plist"),
    "file:Assets": uid("file:JuheMusic-iOS/Resources/Assets.xcassets"),
    "build:Assets": uid("build:Assets.xcassets"),
}
for name in GROUPS:
    U[f"group:{name}"] = uid(f"group:{name}")
for path in SWIFT_SOURCES:
    U[f"file:{path}"] = uid(f"file:{path}")
    U[f"build:{path}"] = uid(f"build:{path}")
for fw in FRAMEWORKS:
    U[f"file:fw:{fw}"] = uid(f"file:fw:{fw}")
    U[f"build:fw:{fw}"] = uid(f"build:fw:{fw}")


def basename(path):
    return os.path.basename(path)


def section(title, body):
    return f"/* Begin {title} section */\n{body}\n/* End {title} section */"


def build_files():
    lines = []
    for path in SWIFT_SOURCES:
        lines.append(
            f"\t\t{U[f'build:{path}']} /* {basename(path)} in Sources */ = "
            f"{{isa = PBXBuildFile; fileRef = {U[f'file:{path}']} /* {basename(path)} */; }};"
        )
    lines.append(
        f"\t\t{U['build:Assets']} /* Assets.xcassets in Resources */ = "
        f"{{isa = PBXBuildFile; fileRef = {U['file:Assets']} /* Assets.xcassets */; }};"
    )
    for fw in FRAMEWORKS:
        lines.append(
            f"\t\t{U[f'build:fw:{fw}']} /* {fw}.framework in Frameworks */ = "
            f"{{isa = PBXBuildFile; fileRef = {U[f'file:fw:{fw}']} /* {fw}.framework */; }};"
        )
    return "\n".join(lines)


def file_refs():
    lines = []
    for path in SWIFT_SOURCES:
        lines.append(
            f"\t\t{U[f'file:{path}']} /* {basename(path)} */ = {{isa = PBXFileReference; "
            f"lastKnownFileType = sourcecode.swift; path = {basename(path)}; sourceTree = \"<group>\"; }};"
        )
    lines.append(
        f"\t\t{U['file:Assets']} /* Assets.xcassets */ = {{isa = PBXFileReference; "
        f"lastKnownFileType = folder.assetcatalog; path = Assets.xcassets; sourceTree = \"<group>\"; }};"
    )
    lines.append(
        f"\t\t{U['file:Info.plist']} /* Info.plist */ = {{isa = PBXFileReference; "
        f"lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = \"<group>\"; }};"
    )
    for fw in FRAMEWORKS:
        lines.append(
            f"\t\t{U[f'file:fw:{fw}']} /* {fw}.framework */ = {{isa = PBXFileReference; "
            f"lastKnownFileType = wrapper.framework; name = {fw}.framework; "
            f"path = System/Library/Frameworks/{fw}.framework; sourceTree = SDKROOT; }};"
        )
    lines.append(
        f"\t\t{U['product']} /* {APP}.app */ = {{isa = PBXFileReference; "
        f"explicitFileType = wrapper.application; includeInIndex = 0; "
        f"path = {APP}.app; sourceTree = BUILT_PRODUCTS_DIR; }};"
    )
    return "\n".join(lines)


def frameworks_phase():
    files = ",\n".join(
        f"\t\t\t\t{U[f'build:fw:{fw}']} /* {fw}.framework in Frameworks */" for fw in FRAMEWORKS
    )
    return (
        f"\t\t{U['frameworksPhase']} /* Frameworks */ = {{\n"
        f"\t\t\tisa = PBXFrameworksBuildPhase;\n"
        f"\t\t\tbuildActionMask = 2147483647;\n"
        f"\t\t\tfiles = (\n{files},\n\t\t\t);\n"
        f"\t\t\trunOnlyForDeploymentPostprocessing = 0;\n\t\t}};"
    )


def groups():
    blocks = []
    for name, paths in GROUPS.items():
        children = ",\n".join(
            f"\t\t\t\t{U[f'file:{p}']} /* {basename(p)} */" for p in paths
        )
        blocks.append(
            f"\t\t{U[f'group:{name}']} /* {name} */ = {{\n"
            f"\t\t\tisa = PBXGroup;\n"
            f"\t\t\tchildren = (\n{children},\n\t\t\t);\n"
            f"\t\t\tname = {name};\n"
            f"\t\t\tpath = {name};\n"
            f"\t\t\tsourceTree = \"<group>\";\n\t\t}};"
        )
    blocks.append(
        f"\t\t{U['group:Resources']} /* Resources */ = {{\n"
        f"\t\t\tisa = PBXGroup;\n"
        f"\t\t\tchildren = (\n"
        f"\t\t\t\t{U['file:Assets']} /* Assets.xcassets */,\n"
        f"\t\t\t);\n"
        f"\t\t\tname = Resources;\n"
        f"\t\t\tpath = Resources;\n"
        f"\t\t\tsourceTree = \"<group>\";\n\t\t}};"
    )
    app_children = ",\n".join(
        f"\t\t\t\t{c}"
        for c in [
            U["group:Models"], U["group:Services"], U["group:ViewModels"],
            U["group:Views"], U["group:Resources"],
            U["file:JuheMusic-iOS/JuheMusicApp.swift"], U["file:Info.plist"],
        ]
    )
    blocks.append(
        f"\t\t{U['appGroup']} /* {APP} */ = {{\n"
        f"\t\t\tisa = PBXGroup;\n"
        f"\t\t\tchildren = (\n{app_children},\n\t\t\t);\n"
        f"\t\t\tpath = {APP};\n"
        f"\t\t\tsourceTree = \"<group>\";\n\t\t}};"
    )
    blocks.append(
        f"\t\t{U['productsGroup']} /* Products */ = {{\n"
        f"\t\t\tisa = PBXGroup;\n"
        f"\t\t\tchildren = (\n"
        f"\t\t\t\t{U['product']} /* {APP}.app */,\n"
        f"\t\t\t);\n"
        f"\t\t\tname = Products;\n"
        f"\t\t\tsourceTree = \"<group>\";\n\t\t}};"
    )
    blocks.append(
        f"\t\t{U['mainGroup']} = {{\n"
        f"\t\t\tisa = PBXGroup;\n"
        f"\t\t\tchildren = (\n"
        f"\t\t\t\t{U['appGroup']} /* {APP} */,\n"
        f"\t\t\t\t{U['productsGroup']} /* Products */,\n"
        f"\t\t\t);\n"
        f"\t\t\tsourceTree = \"<group>\";\n\t\t}};"
    )
    return "\n".join(blocks)


def native_target():
    return (
        f"\t\t{U['target']} /* {APP} */ = {{\n"
        f"\t\t\tisa = PBXNativeTarget;\n"
        f"\t\t\tbuildConfigurationList = {U['targetConfigList']} /* Build configuration list for PBXNativeTarget \"{APP}\" */;\n"
        f"\t\t\tbuildPhases = (\n"
        f"\t\t\t\t{U['sourcesPhase']} /* Sources */,\n"
        f"\t\t\t\t{U['frameworksPhase']} /* Frameworks */,\n"
        f"\t\t\t\t{U['resourcesPhase']} /* Resources */,\n"
        f"\t\t\t);\n"
        f"\t\t\tbuildRules = (\n\t\t\t);\n"
        f"\t\t\tdependencies = (\n\t\t\t);\n"
        f"\t\t\tname = {APP};\n"
        f"\t\t\tproductName = {APP};\n"
        f"\t\t\tproductReference = {U['product']} /* {APP}.app */;\n"
        f"\t\t\tproductType = \"com.apple.product-type.application\";\n\t\t}};"
    )


def project():
    return (
        f"\t\t{U['project']} /* Project object */ = {{\n"
        f"\t\t\tisa = PBXProject;\n"
        f"\t\t\tattributes = {{\n"
        f"\t\t\t\tLastUpgradeCheck = 1600;\n"
        f"\t\t\t\tTargetAttributes = {{\n"
        f"\t\t\t\t\t{U['target']} = {{\n"
        f"\t\t\t\t\t\tCreatedOnToolsVersion = \"16.0\";\n"
        f"\t\t\t\t\t\tLastSwiftMigration = 1600;\n"
        f"\t\t\t\t\t}};\n"
        f"\t\t\t\t}};\n"
        f"\t\t\t}};\n"
        f"\t\t\tbuildConfigurationList = {U['projectConfigList']} /* Build configuration list for PBXProject \"{APP}\" */;\n"
        f"\t\t\tcompatibilityVersion = \"Xcode 14.0\";\n"
        f"\t\t\tdevelopmentRegion = zh-Hans;\n"
        f"\t\t\thasScannedForEncodings = 0;\n"
        f"\t\t\tknownRegions = (\n\t\t\t\ten,\n\t\t\t\tBase,\n\t\t\t\tzh-Hans,\n\t\t\t);\n"
        f"\t\t\tmainGroup = {U['mainGroup']};\n"
        f"\t\t\tproductRefGroup = {U['productsGroup']} /* Products */;\n"
        f"\t\t\tprojectDirPath = \"\";\n"
        f"\t\t\tprojectRoot = \"\";\n"
        f"\t\t\ttargets = (\n\t\t\t\t{U['target']} /* {APP} */,\n\t\t\t);\n\t\t}};"
    )


def resources_phase():
    return (
        f"\t\t{U['resourcesPhase']} /* Resources */ = {{\n"
        f"\t\t\tisa = PBXResourcesBuildPhase;\n"
        f"\t\t\tbuildActionMask = 2147483647;\n"
        f"\t\t\tfiles = (\n"
        f"\t\t\t\t{U['build:Assets']} /* Assets.xcassets in Resources */,\n"
        f"\t\t\t);\n"
        f"\t\t\trunOnlyForDeploymentPostprocessing = 0;\n\t\t}};"
    )


def sources_phase():
    files = ",\n".join(
        f"\t\t\t\t{U[f'build:{p}']} /* {basename(p)} in Sources */" for p in SWIFT_SOURCES
    )
    return (
        f"\t\t{U['sourcesPhase']} /* Sources */ = {{\n"
        f"\t\t\tisa = PBXSourcesBuildPhase;\n"
        f"\t\t\tbuildActionMask = 2147483647;\n"
        f"\t\t\tfiles = (\n{files},\n\t\t\t);\n"
        f"\t\t\trunOnlyForDeploymentPostprocessing = 0;\n\t\t}};"
    )


PROJECT_COMMON = """\
\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tCLANG_ANALYZER_NONNULL = YES;
\t\t\t\tCLANG_ANALYZER_NUMBER_OBJECT_CONVERSION = YES_AGGRESSIVE;
\t\t\t\tCLANG_CXX_LANGUAGE_STANDARD = "gnu++20";
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCLANG_ENABLE_OBJC_ARC = YES;
\t\t\t\tCLANG_ENABLE_OBJC_WEAK = YES;
\t\t\t\tCLANG_WARN_BLOCK_CAPTURE_AUTORELEASING = YES;
\t\t\t\tCLANG_WARN_BOOL_CONVERSION = YES;
\t\t\t\tCLANG_WARN_COMMA = YES;
\t\t\t\tCLANG_WARN_CONSTANT_CONVERSION = YES;
\t\t\t\tCLANG_WARN_DEPRECATED_OBJC_IMPLEMENTATIONS = YES;
\t\t\t\tCLANG_WARN_DIRECT_OBJC_ISA_USAGE = YES_ERROR;
\t\t\t\tCLANG_WARN_DOCUMENTATION_COMMENTS = YES;
\t\t\t\tCLANG_WARN_EMPTY_BODY = YES;
\t\t\t\tCLANG_WARN_ENUM_CONVERSION = YES;
\t\t\t\tCLANG_WARN_INFINITE_RECURSION = YES;
\t\t\t\tCLANG_WARN_INT_CONVERSION = YES;
\t\t\t\tCLANG_WARN_NON_LITERAL_NULL_CONVERSION = YES;
\t\t\t\tCLANG_WARN_OBJC_IMPLICIT_RETAIN_SELF = YES;
\t\t\t\tCLANG_WARN_OBJC_LITERAL_CONVERSION = YES;
\t\t\t\tCLANG_WARN_OBJC_ROOT_CLASS = YES_ERROR;
\t\t\t\tCLANG_WARN_QUOTED_INCLUDE_IN_FRAMEWORK_HEADER = YES;
\t\t\t\tCLANG_WARN_RANGE_LOOP_ANALYSIS = YES;
\t\t\t\tCLANG_WARN_STRICT_PROTOTYPES = YES;
\t\t\t\tCLANG_WARN_SUSPICIOUS_MOVE = YES;
\t\t\t\tCLANG_WARN_UNGUARDED_AVAILABILITY = YES_AGGRESSIVE;
\t\t\t\tCLANG_WARN_UNREACHABLE_CODE = YES;
\t\t\t\tCLANG_WARN__DUPLICATE_METHOD_MATCH = YES;
\t\t\t\tENABLE_STRICT_OBJC_MSGSEND = YES;
\t\t\t\tENABLE_USER_SCRIPT_SANDBOXING = YES;
\t\t\t\tGCC_C_LANGUAGE_STANDARD = gnu17;
\t\t\t\tGCC_DYNAMIC_NO_PIC = NO;
\t\t\t\tGCC_NO_COMMON_BLOCKS = YES;
\t\t\t\tGCC_WARN_64_TO_32_BIT_CONVERSION = YES;
\t\t\t\tGCC_WARN_ABOUT_RETURN_TYPE = YES_ERROR;
\t\t\t\tGCC_WARN_UNDECLARED_SELECTOR = YES;
\t\t\t\tGCC_WARN_UNINITIALIZED_AUTOS = YES_AGGRESSIVE;
\t\t\t\tGCC_WARN_UNUSED_FUNCTION = YES;
\t\t\t\tGCC_WARN_UNUSED_VARIABLE = YES;
\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 17.0;
\t\t\t\tLOCALIZATION_PREFS = "";
\t\t\t\tMTL_FAST_MATH = YES;
\t\t\t\tSDKROOT = iphoneos;"""

PROJECT_DEBUG = PROJECT_COMMON + """
\t\t\t\tCOPY_PHASE_STRIP = NO;
\t\t\t\tDEBUG_INFORMATION_FORMAT = dwarf;
\t\t\t\tENABLE_TESTABILITY = YES;
\t\t\t\tGCC_OPTIMIZATION_LEVEL = 0;
\t\t\t\tGCC_PREPROCESSOR_DEFINITIONS = (
\t\t\t\t\t"DEBUG=1",
\t\t\t\t\t"$(inherited)",
\t\t\t\t);
\t\t\t\tMTL_ENABLE_DEBUG_INFO = INCLUDE_SOURCE;
\t\t\t\tONLY_ACTIVE_ARCH = YES;
\t\t\t\tSWIFT_ACTIVE_COMPILATION_CONDITIONS = "DEBUG $(inherited)";
\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = "-Onone";"""

PROJECT_RELEASE = PROJECT_COMMON + """
\t\t\t\tCOPY_PHASE_STRIP = NO;
\t\t\t\tDEBUG_INFORMATION_FORMAT = "dwarf-with-dsym";
\t\t\t\tENABLE_NS_ASSERTIONS = NO;
\t\t\t\tMTL_ENABLE_DEBUG_INFO = NO;
\t\t\t\tSWIFT_COMPILATION_MODE = wholemodule;
\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = "-O";
\t\t\t\tVALIDATE_PRODUCT = YES;"""

TARGET_COMMON = """\
\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
\t\t\t\tASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor;
\t\t\t\tCODE_SIGN_STYLE = Automatic;
\t\t\t\tCURRENT_PROJECT_VERSION = 1;
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tINFOPLIST_FILE = "JuheMusic-iOS/Info.plist";
\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 17.0;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (
\t\t\t\t\t"$(inherited)",
\t\t\t\t\t"@executable_path/Frameworks",
\t\t\t\t);
\t\t\t\tMARKETING_VERSION = 1.0;
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.example.juhemusic.ios;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t\tSWIFT_EMBED_LIBRARIES_WITH_INSTALL = YES;
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t\tTARGETED_DEVICE_FAMILY = "1,2";"""


def configs():
    out = []
    for uid_, name, settings in [
        (U["projectDebug"], "Debug", PROJECT_DEBUG),
        (U["projectRelease"], "Release", PROJECT_RELEASE),
        (U["targetDebug"], "Debug", TARGET_COMMON + "\n\t\t\t\tDEBUG_INFORMATION_FORMAT = dwarf;"),
        (U["targetRelease"], "Release", TARGET_COMMON + "\n\t\t\t\tDEBUG_INFORMATION_FORMAT = \"dwarf-with-dsym\";"),
    ]:
        out.append(
            f"\t\t{uid_} /* {name} */ = {{\n"
            f"\t\t\tisa = XCBuildConfiguration;\n"
            f"\t\t\tbuildSettings = {{\n{settings}\n\t\t\t}};\n"
            f"\t\t\tname = {name};\n\t\t}};"
        )
    return "\n".join(out)


def config_lists():
    return (
        f"\t\t{U['projectConfigList']} /* Build configuration list for PBXProject \"{APP}\" */ = {{\n"
        f"\t\t\tisa = XCConfigurationList;\n"
        f"\t\t\tbuildConfigurations = (\n"
        f"\t\t\t\t{U['projectDebug']} /* Debug */,\n"
        f"\t\t\t\t{U['projectRelease']} /* Release */,\n"
        f"\t\t\t);\n"
        f"\t\t\tdefaultConfigurationIsVisible = 0;\n"
        f"\t\t\tdefaultConfigurationName = Release;\n\t\t}};\n"
        f"\t\t{U['targetConfigList']} /* Build configuration list for PBXNativeTarget \"{APP}\" */ = {{\n"
        f"\t\t\tisa = XCConfigurationList;\n"
        f"\t\t\tbuildConfigurations = (\n"
        f"\t\t\t\t{U['targetDebug']} /* Debug */,\n"
        f"\t\t\t\t{U['targetRelease']} /* Release */,\n"
        f"\t\t\t);\n"
        f"\t\t\tdefaultConfigurationIsVisible = 0;\n"
        f"\t\t\tdefaultConfigurationName = Release;\n\t\t}};"
    )


def main():
    missing = [p for p in SWIFT_SOURCES if not os.path.exists(os.path.join(PROJECT_DIR, p))]
    if not os.path.exists(os.path.join(PROJECT_DIR, "JuheMusic-iOS/Info.plist")):
        missing.append("JuheMusic-iOS/Info.plist")
    if missing:
        raise SystemExit(f"缺少源码文件，拒绝生成工程：{missing}")

    body = "\n\n".join([
        section("PBXBuildFile", build_files()),
        section("PBXFileReference", file_refs()),
        section("PBXFrameworksBuildPhase", frameworks_phase()),
        section("PBXGroup", groups()),
        section("PBXNativeTarget", native_target()),
        section("PBXProject", project()),
        section("PBXResourcesBuildPhase", resources_phase()),
        section("PBXSourcesBuildPhase", sources_phase()),
        section("XCBuildConfiguration", configs()),
        section("XCConfigurationList", config_lists()),
    ])
    text = (
        "// !$*UTF8*$!\n{\n"
        "\tarchiveVersion = 1;\n"
        "\tclasses = {\n\t};\n"
        "\tobjectVersion = 56;\n"
        "\tobjects = {\n\n"
        + body
        + "\n\t};\n"
        f"\trootObject = {U['project']} /* Project object */;\n"
        "}\n"
    )
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "w", encoding="utf-8") as f:
        f.write(text)
    print(f"wrote {OUT} ({len(text)} bytes)")


if __name__ == "__main__":
    main()
