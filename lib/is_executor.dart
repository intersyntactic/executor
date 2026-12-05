/// Running programs: consent before each run, the working directory confined
/// to a tree, and every command in a process group of its own so a timeout
/// kills everything it started, under a command parent that holds the
/// command's ids and alone signals them.
library;

export 'src/command_parent.dart'
    show
        CommandParent,
        NoCommandParent,
        ProcessContainment,
        installCommandParent;
export 'src/execution.dart';
export 'src/outcome.dart';
export 'src/search_path.dart';
