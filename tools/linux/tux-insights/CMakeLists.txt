# SPDX-License-Identifier: GPL-2.0-or-later
cmake_minimum_required(VERSION 3.21)
project(tux-insights VERSION 1.1.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_AUTOMOC ON)
set(CMAKE_SKIP_RPATH ON)
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release)
endif()
add_compile_options(-Wall -Wextra)
add_link_options(-Wl,--build-id=none)
option(BUILD_TESTING "Build the tests" OFF)

find_package(Qt6 6.4 REQUIRED COMPONENTS Core Gui Widgets Network Qml Quick QuickControls2)
qt_standard_project_setup()

add_library(insights_core STATIC
    src/fsroot.cpp
    src/procparse.cpp
    src/hostparse.cpp
    src/sampler.cpp
    src/graph.cpp
    src/models.cpp
    src/fmt.cpp
    src/controller.cpp)
target_include_directories(insights_core PUBLIC src)
target_link_libraries(insights_core PUBLIC Qt6::Core Qt6::Gui Qt6::Network Qt6::Qml Qt6::Quick)

qt_add_executable(tux-insights src/main.cpp)
set_source_files_properties(qml/Theme.qml PROPERTIES QT_QML_SINGLETON_TYPE TRUE)
qt_add_qml_module(tux-insights
    URI TuxInsights
    VERSION 1.0
    QML_FILES
        qml/Main.qml
        qml/Theme.qml
        qml/Stat.qml
        qml/StatGrid.qml
        qml/GraphFrame.qml
        qml/Tile.qml
        qml/DataTable.qml
        qml/RowSheet.qml
        qml/SortBar.qml
        qml/Segments.qml
        qml/CompositionBar.qml
        qml/UsageBar.qml
        qml/ResourcePanel.qml
        qml/SectionTitle.qml
        qml/ProcTable.qml
        qml/HostNotice.qml
        qml/TaskManager.qml
        qml/PerformancePage.qml
        qml/ProcessesPage.qml
        qml/DetailsPage.qml
        qml/CpuPanel.qml
        qml/MemoryPanel.qml
        qml/DiskPanel.qml
        qml/NetworkPanel.qml
        qml/GpuPanel.qml
        qml/VideoPanel.qml
        qml/EnginePage.qml
        qml/HostPage.qml
        qml/KernelPage.qml
        qml/RawPage.qml
    RESOURCES
        tux-insights.svg)
target_link_libraries(tux-insights PRIVATE insights_core Qt6::Widgets Qt6::QuickControls2)
install(TARGETS tux-insights RUNTIME DESTINATION bin)

if(BUILD_TESTING)
    enable_testing()
    find_package(Qt6 REQUIRED COMPONENTS Test)
    foreach(t parsers host models)
        add_executable(tst_${t} tests/tst_${t}.cpp)
        target_link_libraries(tst_${t} PRIVATE insights_core Qt6::Test)
        target_compile_definitions(tst_${t} PRIVATE FIXTURES="${CMAKE_CURRENT_SOURCE_DIR}/tests")
        add_test(NAME ${t} COMMAND tst_${t})
    endforeach()
endif()
