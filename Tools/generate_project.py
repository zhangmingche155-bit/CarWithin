#!/usr/bin/env python3
"""Generate an Xcode project with the local EasyConn core package for the native iPad/Catalyst app."""
import pathlib, hashlib, json, os, plistlib, subprocess
root = pathlib.Path(__file__).resolve().parents[1]
# 飞Car icon: decode base64-staged AppIcon (binary cannot be pushed via connector).
_icon_b64 = root / 'App/Assets.xcassets/AppIcon.appiconset/AppIcon.png.b64'
if _icon_b64.exists():
    import base64 as _b64
    (root / 'App/Assets.xcassets/AppIcon.appiconset/AppIcon.png').write_bytes(_b64.b64decode(_icon_b64.read_text()))
project = root / 'TDSCarKit.xcodeproj'; project.mkdir(exist_ok=True)
# Keep local signing choices when regenerating an existing project. Explicit environment
# overrides also allow fresh checkouts to be configured without editing generated files.
local_settings = {}
existing = project / 'project.pbxproj'
if existing.exists():
    converted = subprocess.run(['plutil', '-convert', 'xml1', '-o', '-', str(existing)],
                               check=True, capture_output=True)
    previous = plistlib.loads(converted.stdout)['objects']
    for item in previous.values():
        if item.get('isa') == 'PBXNativeTarget' and item.get('name') == 'TDSCarKit':
            configs = previous[item['buildConfigurationList']]['buildConfigurations']
            local_settings = {previous[key]['name']: previous[key]['buildSettings'] for key in configs}
            break
def uid(name): return hashlib.sha1(name.encode()).hexdigest()[:24].upper()
def q(value): return json.dumps(str(value))
objects = []
def add(key, value): objects.append(f'{uid(key)} = {{ {value} }};'); return uid(key)
sources = sorted([*root.glob('App/*.swift'), *root.glob('App/*.m'), *root.glob('App/*.c'), *(root / 'Sources/TDSCarKitCore').rglob('*.swift'), *root.glob('Sources/CTDSCarKitCrypto/*.c')])
refs = []; builds = []
carlink_config = add('ref:App/CarLinkDirect.xcconfig', 'isa = PBXFileReference; lastKnownFileType = text.xcconfig; path = App/CarLinkDirect.xcconfig; sourceTree = "<group>";')
refs.append(carlink_config)
for path in sources:
    relative = str(path.relative_to(root))
    filetype = {'.c':'sourcecode.c.c', '.m':'sourcecode.c.objc', '.swift':'sourcecode.swift'}[path.suffix]
    ref = add('ref:'+relative, f'isa = PBXFileReference; lastKnownFileType = {filetype}; path = {q(relative)}; sourceTree = "<group>";')
    refs.append(ref)
    builds.append(add('build:'+relative, f'isa = PBXBuildFile; fileRef = {ref};'))
assets = add('assets', 'isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = App/Assets.xcassets; sourceTree = "<group>";')
refs.append(assets)
asset_resource = add('assets-build', f'isa = PBXBuildFile; fileRef = {assets};')
resource_builds = [asset_resource]
# Localized app strings and privacy prompts.
localization_path = 'App/Localization/Localizable.xcstrings'
localization_ref = add('ref:'+localization_path, f'isa = PBXFileReference; lastKnownFileType = text.json.xcstrings; path = {q(localization_path)}; sourceTree = "<group>";')
refs.append(localization_ref)
resource_builds.append(add('build:'+localization_path, f'isa = PBXBuildFile; fileRef = {localization_ref};'))
privacy_children = []
for language in ['en', 'zh-Hans']:
    path = f'App/Localization/{language}.lproj/InfoPlist.strings'
    privacy_children.append(add('ref:'+path, f'isa = PBXFileReference; lastKnownFileType = text.plist.strings; name = {q(language)}; path = {q(path)}; sourceTree = "<group>";'))
privacy_group = add('privacy-localizations', f'isa = PBXVariantGroup; children = ({",".join(privacy_children)},); name = InfoPlist.strings; sourceTree = "<group>";')
refs.append(privacy_group)
resource_builds.append(add('privacy-build', f'isa = PBXBuildFile; fileRef = {privacy_group};'))
for license_path in ['App/KCP-LICENSE.txt', 'App/MOTO-HUB-LICENSE.txt', 'LICENSES/KoveMirror-MIT.txt']:
    license_ref = add('ref:'+license_path, f'isa = PBXFileReference; lastKnownFileType = text; path = {q(license_path)}; sourceTree = "<group>";')
    refs.append(license_ref)
    resource_builds.append(add('build:'+license_path, f'isa = PBXBuildFile; fileRef = {license_ref};'))
receiver_path = 'App/Localization/Receiver.en.html'
receiver_ref = add('ref:'+receiver_path, f'isa = PBXFileReference; lastKnownFileType = text.html; path = {q(receiver_path)}; sourceTree = "<group>";')
refs.append(receiver_ref)
resource_builds.append(add('build:'+receiver_path, f'isa = PBXBuildFile; fileRef = {receiver_ref};'))
# Bundle any staged MFi identity files at the app bundle root so the app can load them directly.
for path in sorted(root.glob('App/BundledIdentity/*')):
    relative = str(path.relative_to(root))
    ref = add('ref:'+relative, f'isa = PBXFileReference; lastKnownFileType = file; path = {q(relative)}; sourceTree = "<group>";')
    refs.append(ref)
    resource_builds.append(add('build:'+relative, f'isa = PBXBuildFile; fileRef = {ref};'))
product = add('product', 'isa = PBXFileReference; explicitFileType = wrapper.application; path = TDSCarKit.app; sourceTree = BUILT_PRODUCTS_DIR;')
widget_product = add('widget-product', 'isa = PBXFileReference; explicitFileType = "wrapper.app-extension"; path = ProjectionWidget.appex; sourceTree = BUILT_PRODUCTS_DIR;')
widget_path = 'ProjectionWidget/ProjectionWidget.swift'
widget_ref = add('ref:'+widget_path, f'isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {q(widget_path)}; sourceTree = "<group>";')
refs.append(widget_ref)
widget_builds = [
    add('widget-build:'+widget_path, f'isa = PBXBuildFile; fileRef = {widget_ref};'),
    add('widget-build:App/ProjectionActivity.swift', f'isa = PBXBuildFile; fileRef = {uid("ref:App/ProjectionActivity.swift")};'),
]
widget_loc_path = 'ProjectionWidget/Localizable.xcstrings'
widget_loc = add('ref:'+widget_loc_path, f'isa = PBXFileReference; lastKnownFileType = text.json.xcstrings; path = {q(widget_loc_path)}; sourceTree = "<group>";')
refs.append(widget_loc)
widget_resources = add('widget-loc-build', f'isa = PBXBuildFile; fileRef = {widget_loc};')
add('widget-resources', f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({widget_resources},); runOnlyForDeploymentPostprocessing = 0;')
add('widget-sources', f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(widget_builds)},); runOnlyForDeploymentPostprocessing = 0;')
widget_embed = add('widget-embed', f'isa = PBXBuildFile; fileRef = {widget_product}; settings = {{ ATTRIBUTES = (RemoveHeadersOnCopy, ); }};')
add('embed-extensions', f'isa = PBXCopyFilesBuildPhase; buildActionMask = 2147483647; dstPath = ""; dstSubfolderSpec = 13; files = ({widget_embed},); name = "Embed App Extensions"; runOnlyForDeploymentPostprocessing = 0;')
add('widget-proxy', f'isa = PBXContainerItemProxy; containerPortal = {uid("project")}; proxyType = 1; remoteGlobalIDString = {uid("widget-target")}; remoteInfo = ProjectionWidget;')
add('widget-dependency', f'isa = PBXTargetDependency; target = {uid("widget-target")}; targetProxy = {uid("widget-proxy")};')
products = add('products', f'isa = PBXGroup; name = Products; children = ({product},{widget_product},); sourceTree = "<group>";')
add('group', f'isa = PBXGroup; children = ({",".join(refs + [products])},); sourceTree = "<group>";')
add('sources', f'isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(builds)},); runOnlyForDeploymentPostprocessing = 0;')
add('resources', f'isa = PBXResourcesBuildPhase; buildActionMask = 2147483647; files = ({",".join(resource_builds)},); runOnlyForDeploymentPostprocessing = 0;')
package_ref = add('easyconn-package', 'isa = XCLocalSwiftPackageReference; relativePath = Vendor/OpenCfMotoKit;')
package_product = add('easyconn-product', f'isa = XCSwiftPackageProductDependency; package = {package_ref}; productName = OpenCfMotoCore;')
package_build = add('easyconn-build', f'isa = PBXBuildFile; productRef = {package_product};')
add('frameworks', f'isa = PBXFrameworksBuildPhase; buildActionMask = 2147483647; files = ({package_build},); runOnlyForDeploymentPostprocessing = 0;')
common = {
'PRODUCT_NAME':'TDSCarKit', 'PRODUCT_BUNDLE_IDENTIFIER':'local.tds.carkit', 'SWIFT_VERSION':'5.0',
'IPHONEOS_DEPLOYMENT_TARGET':'16.0', 'MACOSX_DEPLOYMENT_TARGET':'13.3', 'TARGETED_DEVICE_FAMILY':'1,2',
'SDKROOT':'iphoneos','SUPPORTED_PLATFORMS':'iphoneos iphonesimulator macosx', 'SUPPORTS_MACCATALYST':'YES',
'SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD':'YES', 'DERIVE_MACCATALYST_PRODUCT_BUNDLE_IDENTIFIER':'NO',
'INFOPLIST_FILE':'App/Info.plist', 'GENERATE_INFOPLIST_FILE':'NO', 'ASSETCATALOG_COMPILER_APPICON_NAME':'AppIcon', 'CODE_SIGN_STYLE':'Automatic', 'CODE_SIGN_ENTITLEMENTS':'$(TDS_WIFI_ENTITLEMENTS)', 'TDS_WIFI_NAME_DETECTION':'NO',
'SWIFT_OBJC_BRIDGING_HEADER':'App/TDSCarKit-Bridging-Header.h',
'HEADER_SEARCH_PATHS':'$(SRCROOT)/Sources/CTDSCarKitCrypto/include', 'CLANG_ENABLE_MODULES':'YES',
'CLANG_ENABLE_OBJC_ARC':'YES',
'ENABLE_DEBUG_DYLIB':'NO', 'ENABLE_USER_SCRIPT_SANDBOXING':'YES', 'ENABLE_APP_SANDBOX':'NO',
'LD_RUNPATH_SEARCH_PATHS':'$(inherited) @executable_path/Frameworks',
}
for scope in ['project','target']:
    configs=[]
    for name in ['Debug','Release']:
        settings = dict(common) if scope=='target' else {'CLANG_ENABLE_MODULES':'YES'}
        if scope=='target':
            for key, environment in [('PRODUCT_BUNDLE_IDENTIFIER', 'TDS_BUNDLE_IDENTIFIER'),
                                     ('DEVELOPMENT_TEAM', 'TDS_DEVELOPMENT_TEAM')]:
                value = os.environ.get(environment, local_settings.get(name, {}).get(key, settings.get(key)))
                if value is not None: settings[key] = value
        base_configuration = ''
        if scope == 'target':
            conditions = 'DEBUG ' if name == 'Debug' else ''
            settings.update({
                'SWIFT_OPTIMIZATION_LEVEL': '-O', 'DEBUG_INFORMATION_FORMAT': 'dwarf',
                'SWIFT_ACTIVE_COMPILATION_CONDITIONS': conditions + '$(CARLINK_DIRECT_SWIFT_FLAGS)',
                'OTHER_LDFLAGS': '$(inherited) $(CARLINK_DIRECT_LINK_FLAGS)',
            })
            base_configuration = f' baseConfigurationReference = {carlink_config};'
        configs.append(add(scope+name, 'isa = XCBuildConfiguration; name = '+name+';'+base_configuration+' buildSettings = {'+' '.join(f'{k} = {q(v)};' for k,v in settings.items())+'};'))
    add(scope+'configs', f'isa = XCConfigurationList; buildConfigurations = ({",".join(configs)},); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
with (root / 'App/Info.plist').open('rb') as version_file:
    app_version = plistlib.load(version_file)
widget_configs = []
for name in ['Debug', 'Release']:
    app_id = os.environ.get('TDS_BUNDLE_IDENTIFIER', local_settings.get(name, {}).get('PRODUCT_BUNDLE_IDENTIFIER', common['PRODUCT_BUNDLE_IDENTIFIER']))
    team = os.environ.get('TDS_DEVELOPMENT_TEAM', local_settings.get(name, {}).get('DEVELOPMENT_TEAM', ''))
    settings = {
        'PRODUCT_NAME': 'ProjectionWidget', 'PRODUCT_BUNDLE_IDENTIFIER': app_id + '.ProjectionWidget',
        'SWIFT_VERSION': '5.0', 'SDKROOT': 'iphoneos', 'IPHONEOS_DEPLOYMENT_TARGET': '16.2',
        'MACOSX_DEPLOYMENT_TARGET': '13.3', 'SUPPORTS_MACCATALYST': 'YES',
        'DERIVE_MACCATALYST_PRODUCT_BUNDLE_IDENTIFIER': 'NO', 'TARGETED_DEVICE_FAMILY': '1,2',
        'APPLICATION_EXTENSION_API_ONLY': 'YES', 'CODE_SIGN_STYLE': 'Automatic',
        'DEVELOPMENT_TEAM': team, 'SKIP_INSTALL': 'YES',
        'GENERATE_INFOPLIST_FILE': 'YES', 'INFOPLIST_FILE': 'ProjectionWidget/Info.plist',
        'MARKETING_VERSION': app_version['CFBundleShortVersionString'], 'CURRENT_PROJECT_VERSION': app_version['CFBundleVersion'],
        'LD_RUNPATH_SEARCH_PATHS': '$(inherited) @executable_path/Frameworks @executable_path/../../Frameworks',
    }
    widget_configs.append(add('widget'+name, f'isa = XCBuildConfiguration; name = {name}; buildSettings = {{' + ' '.join(f'{k} = {q(v)};' for k,v in settings.items()) + '};'))
add('widget-configs', f'isa = XCConfigurationList; buildConfigurations = ({",".join(widget_configs)},); defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
add('widget-target', f'isa = PBXNativeTarget; name = ProjectionWidget; productName = ProjectionWidget; productReference = {widget_product}; productType = "com.apple.product-type.app-extension"; buildConfigurationList = {uid("widget-configs")}; buildPhases = ({uid("widget-sources")},{uid("widget-resources")},); buildRules = (); dependencies = ();')
add('target',f'isa = PBXNativeTarget; name = TDSCarKit; productName = TDSCarKit; packageProductDependencies = ({package_product},); productReference = {product}; productType = "com.apple.product-type.application"; buildConfigurationList = {uid("targetconfigs")}; buildPhases = ({uid("sources")},{uid("frameworks")},{uid("resources")},{uid("embed-extensions")},); buildRules = (); dependencies = ({uid("widget-dependency")},);')
add('project',f'isa = PBXProject; attributes = {{ LastUpgradeCheck = 1600; }}; buildConfigurationList = {uid("projectconfigs")}; compatibilityVersion = "Xcode 14.0"; developmentRegion = "zh-Hans"; knownRegions = ("zh-Hans", en, Base); mainGroup = {uid("group")}; productRefGroup = {products}; projectDirPath = ""; projectRoot = ""; packageReferences = ({package_ref},); targets = ({uid("target")},{uid("widget-target")},);')
(project/'project.pbxproj').write_text('// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n'+'\n'.join(objects)+f'\n}}; rootObject = {uid("project")}; }}\n')
schemes=project/'xcshareddata/xcschemes';schemes.mkdir(parents=True,exist_ok=True)
reference=f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid("target")}" BuildableName="TDSCarKit.app" BlueprintName="TDSCarKit" ReferencedContainer="container:TDSCarKit.xcodeproj"/>'
(schemes/'TDSCarKit.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="1600" version="1.3">
<BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{reference}</BuildActionEntry></BuildActionEntries></BuildAction>
<LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{reference}</BuildableProductRunnable></LaunchAction>
<ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{reference}</BuildableProductRunnable></ProfileAction>
<AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>''')
print(project)
