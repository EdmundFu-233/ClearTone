find_package(Qt6 REQUIRED COMPONENTS Test)

file(GLOB CT_TEST_SOURCES CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/tst_*.cpp")
# 桌面同步/手工复制可能留下 `foo 2.cpp`。它们不是独立测试目标，若参与 GLOB
# 会生成同名但含空格的可执行文件并与正式测试重复链接 main。
list(FILTER CT_TEST_SOURCES EXCLUDE REGEX " [0-9]+\\.cpp$")

foreach(test_source ${CT_TEST_SOURCES})
    get_filename_component(test_name "${test_source}" NAME_WE)
    add_executable("${test_name}" "${test_source}")
    target_link_libraries("${test_name}" PRIVATE cleartone_lib Qt6::Test)
    set(ct_test_output)
    if(test_name STREQUAL "tst_gui_layout")
        # Windows runners can omit Qt Test's console output. Keep the assertions
        # from the original test invocation available separately from CTest's log.
        list(APPEND ct_test_output -o -,txt -o "${CMAKE_CURRENT_BINARY_DIR}/tst_gui_layout.txt,txt")
    endif()
    add_test(NAME "${test_name}" COMMAND "${test_name}" ${ct_test_output})
    # 界面布局测试要真实平台字体/窗口度量；Windows 的 offscreen 插件没有系统字体。
    # 与应用保持同一 GDI 字体引擎，避免 DirectWrite 映射全部已安装字体。
    set(ct_test_platform "offscreen")
    if(WIN32 AND (test_name STREQUAL "tst_gui_layout" OR test_name STREQUAL "tst_media_keys"))
        set(ct_test_platform "windows:fontengine=gdi")
    endif()
    set_tests_properties("${test_name}" PROPERTIES
        ENVIRONMENT "CLEARTONE_TEST_STORAGE_DIR=${CMAKE_CURRENT_BINARY_DIR}/storage/${test_name};QT_QPA_PLATFORM=${ct_test_platform}"
        TIMEOUT 120)
endforeach()

# 冒烟必须把「本地 helper 健康检查失败」反映到退出码。CTest 的 WILL_FAIL
# 只接受非零，正好锁住曾经“日志报不可用但退出 0”的回归。
add_test(NAME tst_smoke_missing_helper
    COMMAND ClearTone --smoke-test 1)
set_tests_properties(tst_smoke_missing_helper PROPERTIES
    WILL_FAIL TRUE
    ENVIRONMENT "CLEARTONE_HELPER_ROOT=${CMAKE_CURRENT_BINARY_DIR}/missing-helper;QT_QPA_PLATFORM=offscreen;CLEARTONE_TEST_STORAGE_DIR=${CMAKE_CURRENT_BINARY_DIR}/storage/smoke-missing"
    TIMEOUT 60)
