/// Interblock smoothing for progressive files whose later scans are missing
/// (`decompress_smooth_data` in `jdcoefct.c`). Coefficients that are still zero and not
/// yet known exactly are estimated from the DC values of the 5x5 block neighborhood.
extension JPEGDecoder {
    struct SmoothingPlan {
        /// Per component: successive approximation state of the first ten coefficients
        /// for the last scan, and for the scan before it.
        var current: [[Int]]
        var previous: [[Int]]
    }

    /// The plan when smoothing applies (`smoothing_ok`), else nil.
    func smoothingPlan() -> SmoothingPlan? {
        guard progressive, !coefBits.isEmpty else { return nil }
        var useful = false
        var current: [[Int]] = []
        var previous: [[Int]] = []
        for (ci, component) in components.enumerated() {
            guard let table = component.quant else { return nil }
            for position in [0, 1, 8, 16, 9, 2, 3, 10, 17, 24] where table[position] == 0 { return nil }
            if coefBits[ci][0] < 0 { return nil }
            var now = [Int](repeating: 0, count: 10)
            var before = [Int](repeating: -1, count: 10)
            now[0] = coefBits[ci][0]
            for k in 1..<10 {
                if scanCount > 1 { before[k] = previousCoefBits[ci][k] }
                now[k] = coefBits[ci][k]
                if now[k] != 0 { useful = true }
            }
            current.append(now)
            previous.append(before)
        }
        return useful ? SmoothingPlan(current: current, previous: previous) : nil
    }

    private static func estimate(_ num: Int, _ q: Int, _ al: Int) -> Int16 {
        var pred = ((q << 7) + abs(num)) / (q << 8)
        if al > 0, pred >= 1 << al { pred = (1 << al) - 1 }
        return Int16(truncatingIfNeeded: num >= 0 ? pred : -pred)
    }

    /// Visit every real block of one component with its smoothed coefficients.
    func smoothedBlocks(
        _ ci: Int, _ plan: SmoothingPlan,
        _ body: (_ blockRow: Int, _ blockColumn: Int, _ block: UnsafeMutablePointer<Int16>) -> Void
    ) {
        let component = components[ci]
        guard let coefficients = component.coefficients, let table = component.quant else { return }
        let workspace = UnsafeMutablePointer<Int16>.allocate(capacity: 64)
        defer { workspace.deallocate() }
        let q00 = Int(table[0])
        let q01 = Int(table[1])
        let q10 = Int(table[8])
        let q20 = Int(table[16])
        let q11 = Int(table[9])
        let q02 = Int(table[2])
        let q03 = Int(table[3])
        let q12 = Int(table[10])
        let q21 = Int(table[17])
        let q30 = Int(table[24])
        let v = component.v
        let lastRow = lastIMCURow
        let rowStride = component.blocksPerRow * 64
        let lastBlockColumn = component.widthInBlocks - 1
        var window = [Int](repeating: 0, count: 25)

        for blockRowIndex in 0..<component.heightInBlocks {
            let iMCURow = blockRowIndex / v
            let blockRow = blockRowIndex % v
            var blockRows = v
            if iMCURow >= lastRow {
                blockRows = component.heightInBlocks % v
                if blockRows == 0 { blockRows = v }
            }
            if blockRow >= blockRows { continue }
            // libjpeg numbers the row with the block row count of the current iMCU row,
            // which is short in a partial last row; the edge tests below depend on that.
            let imageBlockRow = iMCURow * blockRows + blockRow
            let imageBlockRows = blockRows * (lastRow + 1)
            let bits = iMCURow > lastGoodIMCURow ? plan.previous[ci] : plan.current[ci]
            let changeDC = bits[1...9].allSatisfy { $0 == -1 }

            let here = coefficients + blockRowIndex * rowStride
            let prev = imageBlockRow > 0 ? here - rowStride : here
            let prevPrev = imageBlockRow > 1 ? here - 2 * rowStride : prev
            let next = imageBlockRow < imageBlockRows - 1 ? here + rowStride : here
            let nextNext = imageBlockRow < imageBlockRows - 2 ? here + 2 * rowStride : next
            let rows = [prevPrev, prev, here, next, nextNext]
            for r in 0..<5 {
                let value = Int(rows[r][0])
                for c in 0..<5 { window[r * 5 + c] = value }
            }

            for blockColumn in 0...lastBlockColumn {
                workspace.update(from: here + blockColumn * 64, count: 64)
                if blockColumn == 0, blockColumn < lastBlockColumn {
                    for r in 0..<5 {
                        let value = Int(rows[r][64])
                        window[r * 5 + 3] = value
                        window[r * 5 + 4] = value
                    }
                }
                if blockColumn + 1 < lastBlockColumn {
                    for r in 0..<5 { window[r * 5 + 4] = Int(rows[r][(blockColumn + 2) * 64]) }
                }
                let dc01 = window[0], dc02 = window[1], dc03 = window[2], dc04 = window[3], dc05 = window[4]
                let dc06 = window[5], dc07 = window[6], dc08 = window[7], dc09 = window[8], dc10 = window[9]
                let dc11 = window[10], dc12 = window[11], dc13 = window[12], dc14 = window[13], dc15 = window[14]
                let dc16 = window[15], dc17 = window[16], dc18 = window[17], dc19 = window[18], dc20 = window[19]
                let dc21 = window[20], dc22 = window[21], dc23 = window[22], dc24 = window[23], dc25 = window[24]

                if bits[1] != 0, workspace[1] == 0 {
                    let wide = -dc01 - dc02 + dc04 + dc05 - 3 * dc06 + 13 * dc07 - 13 * dc09 + 3 * dc10
                        - 3 * dc11 + 38 * dc12 - 38 * dc14 + 3 * dc15 - 3 * dc16 + 13 * dc17 - 13 * dc19
                        + 3 * dc20 - dc21 - dc22 + dc24 + dc25
                    let narrow = -7 * dc11 + 50 * dc12 - 50 * dc14 + 7 * dc15
                    workspace[1] = JPEGDecoder.estimate(q00 * (changeDC ? wide : narrow), q01, bits[1])
                }
                if bits[2] != 0, workspace[8] == 0 {
                    let wide = -dc01 - 3 * dc02 - 3 * dc03 - 3 * dc04 - dc05 - dc06 + 13 * dc07 + 38 * dc08
                        + 13 * dc09 - dc10 + dc16 - 13 * dc17 - 38 * dc18 - 13 * dc19 + dc20 + dc21
                        + 3 * dc22 + 3 * dc23 + 3 * dc24 + dc25
                    let narrow = -7 * dc03 + 50 * dc08 - 50 * dc18 + 7 * dc23
                    workspace[8] = JPEGDecoder.estimate(q00 * (changeDC ? wide : narrow), q10, bits[2])
                }
                if bits[3] != 0, workspace[16] == 0 {
                    let wide = dc03 + 2 * dc07 + 7 * dc08 + 2 * dc09 - 5 * dc12 - 14 * dc13 - 5 * dc14
                        + 2 * dc17 + 7 * dc18 + 2 * dc19 + dc23
                    let narrow = -dc03 + 13 * dc08 - 24 * dc13 + 13 * dc18 - dc23
                    workspace[16] = JPEGDecoder.estimate(q00 * (changeDC ? wide : narrow), q20, bits[3])
                }
                if bits[4] != 0, workspace[9] == 0 {
                    let wide = -dc01 + dc05 + 9 * dc07 - 9 * dc09 - 9 * dc17 + 9 * dc19 + dc21 - dc25
                    let narrow = dc10 + dc16 - 10 * dc17 + 10 * dc19 - dc02 - dc20 + dc22 - dc24 + dc04 - dc06
                        + 10 * dc07 - 10 * dc09
                    workspace[9] = JPEGDecoder.estimate(q00 * (changeDC ? wide : narrow), q11, bits[4])
                }
                if bits[5] != 0, workspace[2] == 0 {
                    let wide = 2 * dc07 - 5 * dc08 + 2 * dc09 + dc11 + 7 * dc12 - 14 * dc13 + 7 * dc14 + dc15
                        + 2 * dc17 - 5 * dc18 + 2 * dc19
                    let narrow = -dc11 + 13 * dc12 - 24 * dc13 + 13 * dc14 - dc15
                    workspace[2] = JPEGDecoder.estimate(q00 * (changeDC ? wide : narrow), q02, bits[5])
                }
                if changeDC {
                    if bits[6] != 0, workspace[3] == 0 {
                        let num = q00 * (dc07 - dc09 + 2 * dc12 - 2 * dc14 + dc17 - dc19)
                        workspace[3] = JPEGDecoder.estimate(num, q03, bits[6])
                    }
                    if bits[7] != 0, workspace[10] == 0 {
                        let num = q00 * (dc07 - 3 * dc08 + dc09 - dc17 + 3 * dc18 - dc19)
                        workspace[10] = JPEGDecoder.estimate(num, q12, bits[7])
                    }
                    if bits[8] != 0, workspace[17] == 0 {
                        let num = q00 * (dc07 - dc09 - 3 * dc12 + 3 * dc14 + dc17 - dc19)
                        workspace[17] = JPEGDecoder.estimate(num, q21, bits[8])
                    }
                    if bits[9] != 0, workspace[24] == 0 {
                        let num = q00 * (dc07 + 2 * dc08 + dc09 - dc17 - 2 * dc18 - dc19)
                        workspace[24] = JPEGDecoder.estimate(num, q30, bits[9])
                    }
                    let center = -2 * dc01 - 6 * dc02 - 8 * dc03 - 6 * dc04 - 2 * dc05 - 6 * dc06 + 6 * dc07
                        + 42 * dc08 + 6 * dc09 - 6 * dc10 - 8 * dc11 + 42 * dc12 + 152 * dc13 + 42 * dc14
                        - 8 * dc15 - 6 * dc16 + 6 * dc17 + 42 * dc18 + 6 * dc19 - 6 * dc20 - 2 * dc21
                        - 6 * dc22 - 8 * dc23 - 6 * dc24 - 2 * dc25
                    workspace[0] = JPEGDecoder.estimate(q00 * center, q00, 0)
                }

                body(blockRowIndex, blockColumn, workspace)

                for r in 0..<5 {
                    for c in 0..<4 { window[r * 5 + c] = window[r * 5 + c + 1] }
                }
            }
        }
    }
}
