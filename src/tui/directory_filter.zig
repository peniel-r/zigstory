/// Filter mode for directory-based filtering
pub const FilterMode = enum {
    /// Show all commands from all directories
    global,
    /// Show only commands from current directory
    current_dir,
    /// Show commands from anywhere in the current repository
    repository,

    pub fn toString(self: FilterMode) []const u8 {
        return switch (self) {
            .global => "Global",
            .current_dir => "Current Dir",
            .repository => "Repository",
        };
    }
};

/// Directory filter state
pub const DirectoryFilterState = struct {
    /// Current filter mode
    mode: FilterMode = .global,
    /// Current directory (for current_dir mode)
    current_dir: ?[]const u8 = null,
    /// Root of the repository containing current_dir, when there is one
    repository: ?[]const u8 = null,

    /// Initialize directory filter state
    pub fn init(current_dir: ?[]const u8) DirectoryFilterState {
        return .{
            .mode = .global,
            .current_dir = current_dir,
        };
    }

    /// Cycle through the filter modes; repository only when inside one
    pub fn toggleMode(self: *DirectoryFilterState) void {
        self.mode = switch (self.mode) {
            .global => .current_dir,
            .current_dir => if (self.repository != null) .repository else .global,
            .repository => .global,
        };
    }

    /// Check if filter is active
    pub fn isActive(self: *const DirectoryFilterState) bool {
        return self.mode == .current_dir and self.current_dir != null;
    }
};
