cmake_minimum_required(VERSION 3.31 FATAL_ERROR)
project(sonyxmctl CXX OBJCXX)

set(CMAKE_CXX_STANDARD 20)

# Fetch mos9527/SonyHeadphonesClient for libmdr (the Sony MDR protocol library)
# and patch it for macOS 26 (sync RFCOMM open + option to skip the GUI client).
include(FetchContent)
FetchContent_Declare(shc
    GIT_REPOSITORY https://github.com/mos9527/SonyHeadphonesClient.git
    GIT_TAG 1fea1ee95d6fd1115af01b2fb12e0c5ca356f156 # rewrite branch, 2026-07
    PATCH_COMMAND git apply --ignore-whitespace "${CMAKE_CURRENT_SOURCE_DIR}/patches/macos26-rfcomm.patch"
    UPDATE_DISCONNECTED TRUE
)
set(MDR_BUILD_CLIENT OFF CACHE BOOL "" FORCE)
set(MDR_ENABLE_CODEGEN OFF CACHE BOOL "" FORCE)
FetchContent_MakeAvailable(shc)

# Built as an .app bundle: macOS 26 bluetoothd only allows classic RFCOMM for
# LaunchServices-launched apps (terminal-spawned binaries are classified as
# daemons and fail). Invoke via `open -W sonyxmctl.app --args ...`.
add_executable(sonyxmctl MACOSX_BUNDLE src/main.cpp src/Client.cpp src/BLEConnection.mm)
target_link_libraries(sonyxmctl PRIVATE mdr "-framework CoreBluetooth")
target_compile_definitions(sonyxmctl PRIVATE MDR_PLATFORM_MACOS)
set_target_properties(sonyxmctl PROPERTIES MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/src/Info.plist")

# Ad-hoc sign the bundle so TCC/bluetoothd accept it.
add_custom_command(TARGET sonyxmctl POST_BUILD
    COMMAND codesign -s - -f "$<TARGET_BUNDLE_DIR:sonyxmctl>"
    COMMENT "Ad-hoc signing sonyxmctl.app")

# XMControl.app: the menu bar app (hotkeys, EQ, ambient level...). A separate
# bundle, because LaunchServices hands `open` of an already-running bundle to
# that instance: one bundle can't be both the daemon and the GUI. It drives the
# daemon over its socket and carries sonyxmctl.app inside as its helper.
add_executable(XMControl MACOSX_BUNDLE src/gui/App.mm src/Client.cpp src/gui/AppIcon.icns)
# App icon; regenerate with scripts/make-icon.mm.
set_source_files_properties(src/gui/AppIcon.icns PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
set_source_files_properties(src/gui/App.mm PROPERTIES COMPILE_OPTIONS "-fobjc-arc")
target_compile_definitions(XMControl PRIVATE MDR_PLATFORM_MACOS)
target_link_libraries(XMControl PRIVATE mdr "-framework AppKit" "-framework Carbon" "-framework ServiceManagement")
set_target_properties(XMControl PROPERTIES MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/src/gui/Info.plist")
add_dependencies(XMControl sonyxmctl)
# A target, not POST_BUILD: POST_BUILD only runs on relink, so a changed
# resource or helper alone would leave a stale signature.
add_custom_target(XMControlBundle ALL DEPENDS XMControl
    COMMAND rm -rf "$<TARGET_BUNDLE_DIR:XMControl>/Contents/Helpers"
    COMMAND mkdir -p "$<TARGET_BUNDLE_DIR:XMControl>/Contents/Helpers"
    COMMAND cp -R "$<TARGET_BUNDLE_DIR:sonyxmctl>" "$<TARGET_BUNDLE_DIR:XMControl>/Contents/Helpers/"
    COMMAND codesign -s - -f "$<TARGET_BUNDLE_DIR:XMControl>"
    COMMENT "Embedding sonyxmctl.app and ad-hoc signing XMControl.app")
