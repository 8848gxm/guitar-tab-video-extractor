import AppKit
import Foundation

let arguments = CommandLine.arguments
if arguments.count < 4 {
    fputs("用法：swift tests/scripts/run_app_test.swift APP_PATH TEST_FLAG RESULT_PATH [MOVIE_PATH]\n", stderr)
    exit(64)
}
let appURL = URL(fileURLWithPath: arguments[1])
let testFlag = arguments[2]
let resultURL = URL(fileURLWithPath: arguments[3])
var testArguments = [testFlag]
if testFlag == "--movie-test" {
    guard arguments.count > 4 else { fputs("--movie-test 还需要一个本地视频路径。\n", stderr); exit(66) }
    testArguments.append(arguments[4])
}
guard ["--self-test", "--second-round-test", "--movie-test"].contains(testFlag) else {
    fputs("不支持的测试参数：\(testFlag)\n", stderr)
    exit(65)
}
try? FileManager.default.removeItem(at: resultURL)
let configuration = NSWorkspace.OpenConfiguration()
configuration.arguments = testArguments + ["--test-working-directory", FileManager.default.currentDirectoryPath,
                                           "--test-result-file", resultURL.path]
configuration.activates = false
let semaphore = DispatchSemaphore(value: 0)
var launchError: Error?
var runningApplication: NSRunningApplication?
NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { app, error in
    runningApplication = app
    launchError = error
    semaphore.signal()
}
guard semaphore.wait(timeout: .now() + 30) == .success else {
    fputs("通过 LaunchServices 启动测试 App 超时。\n", stderr)
    exit(70)
}
if let launchError {
    fputs("启动测试 App 失败：\(launchError.localizedDescription)\n", stderr)
    exit(71)
}
guard let app = runningApplication else {
    fputs("LaunchServices 没有返回测试进程。\n", stderr)
    exit(72)
}
print("LaunchServices PID：\(app.processIdentifier)；Bundle ID：\(app.bundleIdentifier ?? "未知")")
let deadline = Date().addingTimeInterval(300)
while !FileManager.default.fileExists(atPath: resultURL.path) && Date() < deadline {
    Thread.sleep(forTimeInterval: 0.1)
}
guard FileManager.default.fileExists(atPath: resultURL.path) else {
    fputs("测试 App 未在 300 秒内写入结果。\n", stderr)
    _ = app.terminate()
    exit(73)
}
Thread.sleep(forTimeInterval: 0.5)
if !app.isTerminated { _ = app.terminate() }
guard let data = try? Data(contentsOf: resultURL),
      let result = try? JSONSerialization.jsonObject(with: data) as? [String: String],
      let status = result["status"] else {
    fputs("测试结果文件无效。\n", stderr)
    exit(74)
}
print("\(status) \(result["test"] ?? "unknown")：\(result["message"] ?? "")")
exit(status == "PASS" ? 0 : 1)
