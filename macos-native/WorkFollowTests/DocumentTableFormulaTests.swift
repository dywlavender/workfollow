import AppKit
import XCTest
@testable import WorkFollow

/// 表格与公式：正文附件渲染、插入/更新、Delta 往返。
@MainActor
final class DocumentTableFormulaTests: XCTestCase {

    func testFormulaTypesetterMeasuresFractionsScriptsAndRadicals() throws {
        let plain = FormulaTypesetter.measuredSize("x")
        let complex = FormulaTypesetter.measuredSize(#"\frac{a+b}{c} + \sqrt{x^2 + y_1}"#)
        XCTAssertGreaterThan(complex.width, plain.width * 2)
        XCTAssertGreaterThan(complex.height, plain.height)
        XCTAssertNotNil(FormulaTypesetter.image(for: #"\sum_{i=1}^{n} \alpha_i"#))
        XCTAssertNotNil(FormulaTypesetter.image(for: "E = mc^2"))
    }

    func testTableNormalizationKeepsRowsRectangular() {
        let table = NativeTable(rows: [["a", "b", "c"], ["d"]])
        XCTAssertEqual(table.rowCount, 2)
        XCTAssertEqual(table.columnCount, 3)
        XCTAssertEqual(table.rows[1], ["d", "", ""])
        var mutable = table
        mutable.addColumn()
        XCTAssertEqual(mutable.columnCount, 4)
        mutable.removeLastRow()
        XCTAssertEqual(mutable.rowCount, 1)
        mutable.removeLastColumn()
        XCTAssertEqual(mutable.columnCount, 3)
    }

}
