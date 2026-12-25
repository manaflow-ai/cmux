import Foundation

/// The dimensions of one rendered cell, in backing pixels. The wire takes
/// two positive UInt16 values together, or neither when the size is unknown.
public nonisolated struct TerminalCellPixels: Hashable, Sendable {
    public let width: Int
    public let height: Int

    public init?(width: Int, height: Int) {
        guard (1...Int(UInt16.max)).contains(width), (1...Int(UInt16.max)).contains(height) else { return nil }
        self.width = width
        self.height = height
    }
}

/// One measurement of the grid and the cells that produced it. A font or
/// backing scale change can change the cell size alone.
public nonisolated struct TerminalSizeReport: Hashable, Sendable {
    public let grid: CellSize
    public let cellPixels: TerminalCellPixels?

    public init(grid: CellSize, cellPixels: TerminalCellPixels? = nil) {
        self.grid = grid
        self.cellPixels = grid.cols > 0 && grid.rows > 0 ? cellPixels : nil
    }

    /// Only a whole grid's exact pixel dimensions identify the cell size.
    public init(grid: CellSize, pixelWidth: Int, pixelHeight: Int) {
        guard grid.cols > 0, grid.rows > 0, pixelWidth > 0, pixelHeight > 0,
              pixelWidth.isMultiple(of: grid.cols), pixelHeight.isMultiple(of: grid.rows) else {
            self.init(grid: grid)
            return
        }
        self.init(grid: grid, cellPixels: TerminalCellPixels(
            width: pixelWidth / grid.cols, height: pixelHeight / grid.rows))
    }
}

// ResizeSurfaceRequest is generated (bindings.json, family TerminalIO); its response stays here.
extension ResizeSurfaceRequest {
    public struct Response: Decodable, Sendable, Equatable {
        public var accepted: Bool
    }
}

public enum LeaseOutcome: String, Sendable, Codable {
    case applied, passive, superseded
}

// ResizeAttachedViewRequest is generated (bindings.json, family TerminalIO); its response stays here.
extension ResizeAttachedViewRequest {
    init(surface: SurfaceID, lease: String, report: TerminalSizeReport) {
        self.init(surface: surface, lease: lease, cols: report.grid.cols, rows: report.grid.rows,
                  cellWidth: report.cellPixels?.width, cellHeight: report.cellPixels?.height)
    }

    public struct Response: Decodable, Sendable, Equatable {
        public var accepted: Bool
        public var outcome: LeaseOutcome?
    }
}
