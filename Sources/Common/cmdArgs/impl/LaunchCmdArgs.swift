// mur — start a program and put the window it opens on this workspace.
public struct LaunchCmdArgs: CmdArgs {
    /*conforms*/ public var commonState: CmdArgsCommonState
    public init(rawArgs: StrArrSlice) { self.commonState = .init(rawArgs) }
    public static let parser: CmdParser<Self> = .init(
        kind: .launch,
        allowInConfig: true,
        help: launch_help_generated,
        flags: [
            "--app": singleValueSubArgParser(\.app, "<bundle-id>", Result.success),
            "--workspace": workspaceSubArgParser(),
            "--cwd": singleValueSubArgParser(\.cwd, "<cwd>", Result.success),
            "--": ArgParser(\.command, restOfArgs),
        ],
        posArgs: [],
    )

    /// The app whose window to expect. Read from the command when not given.
    public var app: String? = nil
    /// The program and its arguments: everything after `--`.
    public var command: [String] = []
    /// The CLI's working directory (put first by the CLI, see `_main.swift`):
    /// the program starts there.
    public var cwd: String? = nil
}

/// Everything left: after `--` nothing is a flag of mur's.
private func restOfArgs(_ input: SubArgParserInput) -> ParsedCliArgs<[String]> {
    let rest = input.args.slice(input.index...)?.toArray() ?? []
    return rest.isEmpty
        ? .fail("'--' must be followed by '<program> [<arg>...]'", advanceBy: 0)
        : .succ(rest, advanceBy: rest.count)
}
