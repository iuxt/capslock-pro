import Darwin

func main() throws {
    let usage = "用法：capslock-pro status | start | restore | window [参数] | brightness [参数]"
    let args = CommandLine.arguments.dropFirst()
    let mode = args.first ?? "status"
    let parameters = Array(args.dropFirst())
    switch mode {
    case "window":
        return runWindowCommand(parameters)
    case "brightness":
        return try runBrightnessCommand(parameters)
    case "-h", "--help":
        print(usage)
    case "status" where parameters.isEmpty:
        try printKeyboardStatus()
    case "start" where parameters.isEmpty:
        try startKeyboard()
    case "restore" where parameters.isEmpty:
        try restoreKeyboard()
    default: throw Failure(usage)
    }
}

do { try main() }
catch { writeStderr("\(error)"); exit(1) }
