import Foundation

/// Where something sits on the receipt photo, normalised 0…1 with the origin at the top left.
struct OCRBox: Codable, Equatable, Hashable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var midY: Double { y + height / 2 }
    var maxX: Double { x + width }
    var maxY: Double { y + height }

    func union(_ other: OCRBox) -> OCRBox {
        let minX = min(x, other.x)
        let minY = min(y, other.y)
        return OCRBox(x: minX, y: minY, width: max(maxX, other.maxX) - minX, height: max(maxY, other.maxY) - minY)
    }
}

/// One piece of text the recogniser found, with its position.
struct OCRFragment: Codable, Equatable {
    var text: String
    var box: OCRBox
    /// How much the text line rises or falls across the photo (Δy / Δx in normalised units, y down);
    /// nil when unknown. A tilted photo puts a line's price higher or lower than its name.
    var slope: Double? = nil
}

/// One printed line of the receipt: its fragments left to right.
struct ReceiptRow: Codable, Equatable {
    var fragments: [OCRFragment]
    /// The line's words in another language, and which one (BCP 47).
    var translation: String?
    var translationLanguage: String?

    var text: String { fragments.map(\.text).joined(separator: " ") }
    var box: OCRBox? {
        fragments.map(\.box).reduce(nil) { partial, box in partial?.union(box) ?? box }
    }
}

/**
 * Receipts are two columns (name … price) that the recogniser often returns as separate pieces.
 * Pieces whose vertical centres lie within half a typical line height of each other form one row.
 * A tilted photo is straightened first: the typical slope of the wider pieces says how far a line
 * rises across the page, and each piece is compared at the left edge instead of where it sits.
 */
enum LineGrouper {
    static func rows(_ fragments: [OCRFragment]) -> [ReceiptRow] {
        let pieces = fragments.filter { !$0.text.trimmed.isEmpty }
        guard !pieces.isEmpty else { return [] }
        let skew = skew(of: pieces)
        func level(_ piece: OCRFragment) -> Double {
            piece.box.midY - skew * (piece.box.x + piece.box.width / 2)
        }
        let sorted = pieces.sorted { level($0) < level($1) }
        let heights = sorted.map(\.box.height).sorted()
        let tolerance = max(heights[heights.count / 2] * 0.5, 0.002)

        var rows: [[OCRFragment]] = []
        var centres: [Double] = []
        for piece in sorted {
            if let last = rows.indices.last, abs(centres[last] - level(piece)) <= tolerance {
                rows[last].append(piece)
                centres[last] = rows[last].map(level).reduce(0, +) / Double(rows[last].count)
            } else {
                rows.append([piece])
                centres.append(level(piece))
            }
        }
        // Hebrew and Arabic lines read right to left: their pieces go in that order, so the price (on the
        // left) comes last, as on a left-to-right receipt.
        return rows.map { pieces in
            let rightToLeft = isRightToLeft(pieces.map(\.text).joined())
            return ReceiptRow(fragments: pieces.sorted { rightToLeft ? $0.box.x > $1.box.x : $0.box.x < $1.box.x })
        }
    }

    /// Mostly Hebrew or Arabic letters.
    static func isRightToLeft(_ text: String) -> Bool {
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        let rightToLeft = letters.filter { (0x0590...0x08FF).contains($0.value) || (0xFB1D...0xFEFF).contains($0.value) }
        return rightToLeft.count * 2 > letters.count
    }

    /// The median slope of pieces wide enough to measure it; 0 when there are none or it's implausible.
    static func skew(of pieces: [OCRFragment]) -> Double {
        let slopes = pieces.filter { $0.box.width >= 0.15 }.compactMap(\.slope).sorted()
        guard !slopes.isEmpty else { return 0 }
        let median = slopes[slopes.count / 2]
        return abs(median) < 0.25 ? median : 0
    }
}

struct ParsedItem: Equatable {
    var name: String
    /// Line total in minor units.
    var amount: Int64
    var quantity: Int
    var box: OCRBox?
}

/// What the parser read off a receipt. Everything is editable afterwards; nothing here is trusted blindly.
struct ParsedReceipt: Equatable {
    /// The first line that looks like a name: usually the shop or restaurant.
    var merchant: String?
    var date: Date?
    /// The currency printed on the receipt; nil when it doesn't say (or only says "$").
    var currency: CurrencyCode?
    var items: [ParsedItem] = []
    var subtotal: Int64?
    var tax: Int64 = 0
    /// VAT-style tax already inside the prices (shown, not added).
    var taxIncluded = true
    var tip: Int64 = 0
    var service: Int64 = 0
    var discount: Int64 = 0
    /// The total printed on the receipt.
    var total: Int64?

    var itemsTotal: Int64 { items.reduce(0) { $0 + $1.amount } }
    var computedTotal: Int64 { itemsTotal + (taxIncluded ? 0 : tax) + tip + service - discount }
    /// Printed total minus what the lines add up to; nil without a printed total.
    var mismatch: Int64? { total.map { $0 - computedTotal } }

    // Bookkeeping while reading: where the first item was, and lines used as names for the line below.
    var firstItemLine: Int?
    var usedNameLines: Set<Int> = []

    static func == (lhs: ParsedReceipt, rhs: ParsedReceipt) -> Bool {
        lhs.merchant == rhs.merchant && lhs.date == rhs.date && lhs.currency == rhs.currency && lhs.items == rhs.items
            && lhs.subtotal == rhs.subtotal && lhs.tax == rhs.tax && lhs.taxIncluded == rhs.taxIncluded && lhs.tip == rhs.tip
            && lhs.service == rhs.service && lhs.discount == rhs.discount && lhs.total == rhs.total
    }
}

/**
 * Turns receipt rows into items, extras and a total. Pure: no Vision, so every rule is unit-tested.
 *
 *  1. The currency comes from codes and symbols on the receipt (falling back to `currency`).
 *  2. The decimal separator is decided once per receipt, by which one most prices end with.
 *  3. A row's price is its right-most amount. Its words decide what it is: an item, or a subtotal,
 *     total, tax, tip, service charge, discount or payment line, in about 20 languages.
 *  4. The total is whichever printed total the lines add up to, at the bottom or (hotel folios) at the
 *     top. After it only tax breakdowns are read.
 *  5. Whether tax is added on top or already included is decided by which sum matches the total.
 */
enum ReceiptParser {
    /// `detectCurrency: false` reads the receipt in `currency` whatever it prints (the user picked it).
    static func parse(_ rows: [ReceiptRow], currency hint: CurrencyCode, detectCurrency shouldDetect: Bool = true, now: Date = Date()) -> ParsedReceipt {
        let detected = shouldDetect ? detectCurrency(rows) : nil
        let currency = detected ?? hint
        let tokensByRow = rows.map { moneyTokens(in: $0.text) }
        let labels = rows.map { label(of: $0.text) }
        // A line is what its words before the price say: "¥3,000 (税込)消費税率10%" is a price with a note
        // that tax is included, not a tax line.
        let categories = rows.map { classify(label(of: classifiedText($0.text))) }
        var style = NumberStyle.detect(tokensByRow.flatMap { $0 }, currencyDigits: Money.minorDigits(currency))
        // Whether prices carry a sign is decided by the item lines alone: Japanese shops print "¥" on
        // the subtotals and totals but not on the items.
        if style.decimals == 0 {
            style.marksRequired = NumberStyle.marksRequired(zip(tokensByRow, categories).filter { $0.1 == nil }.flatMap { $0.0 })
        }
        let scale = Money.scale(currency)

        // Pass 1: what each line is.
        var lines: [Line] = []
        for (index, row) in rows.enumerated() {
            // The right-most amount, or the right-most with a currency sign: on two-column slips
            // ("利用金額 ¥520- 伝票番号 04320") the bare number after it is a slip number.
            let tokens = tokensByRow[index]
            let price = (tokens.last(where: \.marked) ?? tokens.last).flatMap { style.value($0, scale: scale) }
            let label = labels[index]
            var category = categories[index]
            let name = cleanName(row.text)
            // "TOTAL" on one line and the amount on the next.
            if category == nil, price != nil, letterCount(name) < 2,
               let above = lines.last, above.price == nil, above.category != nil {
                category = above.category
            }
            lines.append(Line(
                index: index, text: row.text, price: price, category: category, name: name, box: row.box,
                saysIncluded: category == .tax && containsAny(label, includedMarkers),
                smallPrice: price == nil ? smallPrice(row.text, style: style, scale: scale) : nil,
                firstFragment: row.fragments.count > 1 ? row.fragments.first?.text : nil
            ))
        }

        // Pass 2: which printed total the lines belong to. Most receipts end with it; hotel folios and
        // some invoices print it first ("AMOUNT DUE" at the top). Every total is tried both ways and the
        // reading whose lines add up best wins.
        let totals = lines.filter { $0.category == .total && $0.price != nil }.map(\.index)
        let payments = lines.filter { $0.category == .payment && $0.price != nil }.map(\.index)
        func stop(after start: Int) -> Int {
            ((totals + payments).filter { $0 > start } + [lines.count]).min() ?? lines.count
        }
        var readings: [Reading] = []
        if totals.isEmpty {
            let end = payments.first ?? lines.count
            readings.append(Reading(range: 0..<end, total: nil, tail: end, footer: true))
        }
        for index in totals {
            readings.append(Reading(range: 0..<index, total: lines[index].price.map(abs), tail: index, footer: true))
            readings.append(Reading(range: (index + 1)..<max(index + 1, stop(after: index)), total: lines[index].price.map(abs), tail: stop(after: index), footer: false))
        }
        let scored = readings.map { reading -> (reading: Reading, receipt: ParsedReceipt, gap: Int64) in
            var receipt = collect(lines, in: reading.range)
            receipt.total = reading.total
            // How far the lines are from the total, with the tax either inside the prices or on top.
            let gap = reading.total.map { total -> Int64 in
                let base = receipt.itemsTotal + receipt.tip + receipt.service - receipt.discount
                return min(abs(total - base), abs(total - base - receipt.tax))
            } ?? 0
            return (reading, receipt, gap)
        }
        guard let best = scored.min(by: { a, b in
            if a.gap != b.gap { return a.gap < b.gap }
            if a.receipt.items.count != b.receipt.items.count { return a.receipt.items.count > b.receipt.items.count }
            if a.reading.footer != b.reading.footer { return a.reading.footer }
            return a.reading.tail > b.reading.tail
        }) else { return ParsedReceipt() }

        let reading = best.reading
        func finish(_ lines: [Line]) -> ParsedReceipt {
            var result = collect(lines, in: reading.range)
            result.total = reading.total
            result.currency = detected
            result.date = detectDate(rows, now: now)
            result.merchant = merchant(lines, before: result.firstItemLine ?? lines.count, skipping: result.usedNameLines)
            // After the total only tax breakdowns are read ("davon MwSt 19% 0,97").
            let taxAfterTotal = lines.filter { $0.index > reading.tail && $0.category == .tax }.compactMap(\.price).map(abs).reduce(0, +)
            let includedHint = lines.contains(where: \.saysIncluded)
            resolveTax(&result, taxAfterTotal: taxAfterTotal, includedHint: includedHint)
            return result
        }
        // Lines short of the total by exactly what a short bare number says ("袋 4", left out as maybe a
        // count) are items after all.
        func withShortPrices(_ result: ParsedReceipt) -> ParsedReceipt {
            guard let gap = result.mismatch, gap > 0, let first = result.firstItemLine else { return result }
            let candidates = lines.filter {
                reading.range.contains($0.index) && $0.index > first && $0.price == nil && $0.category == nil
                    && $0.smallPrice != nil && letterCount($0.name) >= 2
            }
            let matching = candidates.filter { $0.smallPrice == gap }
            let recovered = matching.count == 1 ? matching
                : candidates.compactMap(\.smallPrice).reduce(0, +) == gap ? candidates : []
            guard !recovered.isEmpty else { return result }
            var amended = lines
            for line in recovered { amended[line.index].price = line.smallPrice }
            return finish(amended)
        }
        var result = withShortPrices(finish(lines))

        // A card slip lists no items, only the amount charged: its other numbers are slip, terminal and
        // approval numbers. Unless they happen to add up (a shop receipt with the card slip printed
        // below it), only the total is kept.
        // Amounts read off the layout: whatever is printed to the right of a total label, however its
        // sign and spacing came out. Whole-unit currencies only (yen, won), where slips print them so.
        let laidOut = style.decimals == 0 ? layoutTotals(rows, scale: scale) : []
        if result.total == nil || result.mismatch != 0, isCardSlip(labels) {
            var slip = ParsedReceipt()
            slip.merchant = result.merchant
            slip.date = result.date
            slip.currency = result.currency
            // The amount charged is printed with a sign, usually twice ("金額 ¥3,860", "合計金額 ¥3,860"):
            // the most frequent amount wins, then the largest. A misread total line can't win on its own.
            let marked = tokensByRow.indices.filter { categories[$0] != .payment }
                .flatMap { tokensByRow[$0].filter { $0.marked && !$0.negative } }
                .compactMap { style.value($0, scale: scale) }
                .filter { $0 > 0 }
            slip.total = mostFrequent(marked + laidOut) ?? result.total
            result = slip
        } else if result.total == nil, let total = mostFrequent(laidOut) {
            result.total = total
        }
        return result
    }

    /// The most frequent value, the largest on a tie.
    private static func mostFrequent(_ values: [Int64]) -> Int64? {
        let counts = Dictionary(values.map { ($0, 1) }, uniquingKeysWith: +)
        return counts.max { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }?.key
    }

    /// Words that label a total on its own line, with the amount printed to the right.
    private static let totalLabels = ["合計", "金額", "合计", "합계", "total", "amount"]

    /**
     * Amounts found by where they sit, not by how the line was split into rows: for each total label,
     * the pieces of text to its right on the nearest line (big amounts are often printed between two
     * labels, half a line up). Their digits are read whatever the sign came out as ("¥", "Y", "\\",
     * a stray character) and however wide they were spaced ("¥2, 5 0 0").
     */
    static func layoutTotals(_ rows: [ReceiptRow], scale: Int64) -> [Int64] {
        let pieces = rows.flatMap(\.fragments)
        var totals: [Int64] = []
        for label in pieces {
            let words = Self.label(of: label.text)
            guard totalLabels.contains(where: { words.contains($0) }), !words.contains("sub") else { continue }
            let band = label.box.height * 1.5
            let right = pieces.filter { piece in
                piece.box.x > label.box.x + label.box.width * 0.5
                    && abs(piece.box.midY - label.box.midY) <= max(band, piece.box.height * 1.5)
            }
            // Of what is to the right, the line with digits nearest the label's height.
            guard let nearest = right.filter({ $0.text.contains(where: \.isNumber) }).min(by: { abs($0.box.midY - label.box.midY) < abs($1.box.midY - label.box.midY) }) else { continue }
            let line = right.filter { abs($0.box.midY - nearest.box.midY) <= max($0.box.height, nearest.box.height) * 0.5 }
                .sorted { $0.box.x < $1.box.x }
            // The first amount, and the pieces carrying on its digits ("¥2," "500"), up to the next words.
            guard let start = line.firstIndex(where: { $0.text.contains(where: \.isNumber) }) else { continue }
            var text = line[start].text
            for piece in line[(start + 1)...] {
                guard piece.text.allSatisfy({ $0.isNumber || ",.，、 ".contains($0) }) else { break }
                text += piece.text
            }
            if let amount = layoutAmount(text.filter { !$0.isWhitespace }) { totals.append(amount * scale) }
        }
        return totals
    }

    /// "¥2,500", "Y2，500", "\\2,5 0 0" with spaces gone → 2500: the first grouped number in the text.
    private static func layoutAmount(_ text: String) -> Int64? {
        let normalized = text.replacingOccurrences(of: #"[，、]"#, with: ",", options: .regularExpression)
        guard let regex = try? NSRegularExpression(pattern: #"\d{1,3}(?:[,.]\d{3})+|\d{3,7}"#) else { return nil }
        let matches = regex.matches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized))
        guard let first = matches.first, let range = Range(first.range, in: normalized) else { return nil }
        let value = Int64(normalized[range].filter(\.isNumber)) ?? 0
        return value > 0 ? value : nil
    }

    /// Words only card slips print.
    private static let cardSlipMarkers = [
        "売上票", "ご利用控", "利用控", "承認番号", "伝票番号", "処理通番", "端末番号", "加盟店名", "カード会社", "有効期限",
        "sales slip", "approval code", "approval no", "slip no", "card company", "exp date", "terminal",
    ]

    static func isCardSlip(_ labels: [String]) -> Bool {
        let text = labels.joined(separator: "\n")
        return cardSlipMarkers.filter { text.contains(normalized($0)) }.count >= 3
    }

    /// Labels that name the shop on the line itself: "加盟店名 ゴウラエキ", "Merchant name: Café Rex".
    private static let merchantLabels = ["加盟店名", "加盟店", "店舗名", "店名", "merchant name", "store name", "shop name"]

    private static func labelledMerchant(_ text: String) -> String? {
        let text = text.trimmed
        for label in merchantLabels {
            guard let range = text.range(of: label, options: [.anchored, .caseInsensitive, .widthInsensitive]) else { continue }
            let name = cleanName(String(text[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ":：").union(.whitespaces)))
            return letterCount(name) >= 2 ? name : nil
        }
        return nil
    }

    /// The part of a line that says what it is: the words before its price, or, when the price comes
    /// first, the whole line without notes on how it was taxed ("(税込)", "消費税率10%").
    static func classifiedText(_ text: String) -> String {
        let words = joiningSpacedAmounts(text).split(whereSeparator: \.isWhitespace).map(String.init)
        let tokens = words.map(moneyToken)
        guard let index = tokens.lastIndex(where: { $0?.marked == true }) ?? tokens.lastIndex(where: { $0 != nil }) else { return text }
        let before = words[..<index].joined(separator: " ")
        if before.contains(where: \.isLetter) { return before }
        return withoutTaxNotes(text)
    }

    /// The line without notes on how its price was taxed: "(税込)", "税抜", "消費税率10%".
    static func withoutTaxNotes(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"[(（]?\s*(税込み?|税抜き?|内税|外税)\s*[)）]?|消費税率?\s*\d+\s*[%％]"#, with: " ", options: .regularExpression
        )
    }

    /// The text with the spaces between CJK characters taken out, for matching keywords: receipts
    /// print "小 計" and "合 計" spaced out.
    static func label(of text: String) -> String {
        normalized(text).replacingOccurrences(of: #"(?<=[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}\p{Hebrew}])\s+(?=[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}\p{Hebrew}])"#, with: "", options: .regularExpression)
    }

    /// A one- or two-digit whole-unit amount ending the line ("袋 4"): not a price on its own, since
    /// counts and seat numbers look the same, but one if the total says so.
    private static func smallPrice(_ text: String, style: NumberStyle, scale: Int64) -> Int64? {
        guard style.decimals == 0,
              let last = text.split(whereSeparator: \.isWhitespace).last,
              let token = moneyToken(String(last)), !token.negative, !token.marked,
              token.core.count <= 2, token.core.allSatisfy(\.isNumber),
              let value = Int64(token.core), value > 0
        else { return nil }
        return value * scale
    }

    /// One receipt line as pass 1 understood it.
    private struct Line {
        var index: Int
        var text: String
        var price: Int64?
        var category: LineCategory?
        var name: String
        var box: OCRBox?
        /// A tax line saying the tax is already inside the prices ("incl.", "内").
        var saysIncluded: Bool
        /// A short bare number ending the line, kept in case the total shows it was a price.
        var smallPrice: Int64?
        /// The left-most piece when the line has several: "近畿日本鉄道" in "近畿日本鉄道  クレジットご利用控".
        var firstFragment: String?
    }

    /// A way to read the receipt: these lines are its items, and this is their total.
    private struct Reading {
        var range: Range<Int>
        var total: Int64?
        /// The line after which only tax breakdowns follow.
        var tail: Int
        /// The total comes after its lines (the usual way) rather than before them.
        var footer: Bool
    }

    /// Items and extras from the lines in `range`. Totals and payment lines inside it are skipped.
    private static func collect(_ lines: [Line], in range: Range<Int>) -> ParsedReceipt {
        var result = ParsedReceipt()
        // Japanese receipts print one subtotal per tax rate ("小計(税抜 8%)", "小計(税抜10%)"): those add up.
        var plainSubtotal: Int64?
        var rateSubtotals: Int64?
        for line in lines[range] {
            guard let price = line.price else { continue }
            let above = line.index > range.lowerBound && lines[line.index - 1].price == nil ? lines[line.index - 1] : nil
            switch line.category {
            case .subtotal?:
                if line.text.contains("%") || line.text.contains("％") {
                    rateSubtotals = (rateSubtotals ?? 0) + abs(price)
                } else {
                    plainSubtotal = abs(price)
                }
                result.subtotal = plainSubtotal ?? rateSubtotals
            case .total?, .payment?, .note?:
                continue
            case .tax?:
                result.tax += abs(price)
            case .tip?:
                result.tip += abs(price)
            case .service?:
                result.service += abs(price)
            case .discount?:
                result.discount += abs(price)
            case nil:
                // "2 x 1,49" under the item it belongs to.
                if let quantity = quantityOnly(line.text), above == nil, !result.items.isEmpty {
                    result.items[result.items.count - 1].quantity = quantity
                    continue
                }
                if price < 0 {
                    result.discount += -price
                    continue
                }
                guard price != 0 else { continue }
                var name = line.name
                var box = line.box
                var firstLine = line.index
                // Name on one line, quantity and price on the next.
                if letterCount(name) < 2, let above, above.category == nil, letterCount(above.name) >= 2 {
                    name = above.name
                    box = [above.box, line.box].compactMap { $0 }.reduce(OCRBox?.none) { $0?.union($1) ?? $1 }
                    result.usedNameLines.insert(above.index)
                    firstLine = above.index
                }
                if result.firstItemLine == nil { result.firstItemLine = firstLine }
                result.items.append(ParsedItem(name: name, amount: price, quantity: quantity(in: line.text), box: box))
            }
        }
        return result
    }

    /// Words like "Receipt" and guest-name lines head many receipts; the shop's name is the first line
    /// that is neither.
    private static let notMerchants: Set<String> = [
        "receipt", "invoice", "tax invoice", "bill", "check", "quittung", "rechnung", "beleg", "kassenbon", "recibo",
        "ricevuta", "scontrino", "facture", "ticket", "recu", "bon", "paragon", "fis", "hoa đon", "領収書", "領収証",
        "レシート", "收据", "发票", "영수증", "ใบเสร็จรับเงิน", "usage details", "copy", "customer copy",
    ]

    private static func merchant(_ lines: [Line], before end: Int, skipping used: Set<Int>) -> String? {
        if let named = lines.lazy.compactMap({ labelledMerchant($0.text) }).first { return named }
        for line in lines.prefix(end) where line.price == nil && !used.contains(line.index) {
            var name = line.name
            // A heading that also says what the slip is ("… クレジットご利用控"): its first piece may be the name.
            if line.category != nil {
                guard let first = line.firstFragment, classify(label(of: first)) == nil else { continue }
                name = cleanName(first)
            }
            let key = label(of: name).trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
            guard letterCount(name) >= 3, !notMerchants.contains(key) else { continue }
            // The raw text too: "MR./MS." is dropped from the name for its slash.
            let guest = #"^(mr|ms|mrs|miss|guest|name)\b"#
            if [key, normalized(line.text)].contains(where: { $0.range(of: guest, options: .regularExpression) != nil }) { continue }
            return name
        }
        return nil
    }

    /// Tax added on top (US, Thai service + VAT) or already in the prices (EU, Japan): whichever sum
    /// matches the printed total wins; markers like "incl." decide when nothing matches.
    private static func resolveTax(_ result: inout ParsedReceipt, taxAfterTotal: Int64, includedHint: Bool) {
        if result.tax == 0 {
            result.tax = taxAfterTotal
            result.taxIncluded = true
            return
        }
        let extras = result.tip + result.service - result.discount
        let base = result.itemsTotal + extras
        func near(_ value: Int64) -> Bool {
            guard let total = result.total else { return false }
            return abs(value - total) <= 2
        }
        if near(base) {
            result.taxIncluded = true
        } else if near(base + result.tax) {
            result.taxIncluded = false
        } else if let subtotal = result.subtotal, near(subtotal + result.tax + extras) {
            result.taxIncluded = false
        } else if let subtotal = result.subtotal, near(subtotal + extras) {
            result.taxIncluded = true
        } else {
            result.taxIncluded = includedHint || taxAfterTotal > 0
        }
    }

    // MARK: Line kinds

    enum LineCategory: CaseIterable {
        case subtotal, total, tax, tip, service, discount, payment
        /// A remark about the line above ("המחיר כולל פיקדון 0.30": the price includes a deposit): no amount
        /// of its own.
        case note
    }

    private static let keywords: [LineCategory: [String]] = [
        .note: ["המחיר כולל", "price includes", "incl. deposit"],
        .subtotal: [
            "subtotal", "sub total", "sub-total", "zwischensumme", "sous-total", "sous total", "subtotale",
            "subtotaal", "промежуточный итог", "подытог", "小計", "小计", "税込小計", "소계", "ยอดรวมย่อย",
            "tạm tính", "ara toplam", "suma częściowa", "mezisoučet", "välisumma", "סכום ביניים", "ביניים",
        ],
        .total: [
            "total", "grand total", "totale", "gesamt", "gesamtbetrag", "summe", "importe", "montant", "totaal",
            "итого", "всего", "к оплате", "合計", "合计", "总计", "總計", "税込合計", "お会計", "합계", "총액",
            "รวมทั้งสิ้น", "ยอดรวม", "ยอดสุทธิ", "tổng", "toplam", "razem", "suma", "celkem", "yhteensä",
            "利用金額", "ご利用金額", "お支払金額", "支払金額", "ご請求金額", "請求金額", "お会計金額",
            "לתשלום", "סה\"כ", "סה״כ", "סך הכל", "סה\"כ לתשלום",
            "amount due", "balance due", "to pay", "a pagar", "à payer", "zu zahlen", "da pagare", "te betalen",
        ],
        .tax: [
            "tax", "sales tax", "vat", "mwst", "ust", "tva", "iva", "btw", "gst", "hst", "pst", "qst", "moms",
            "ндс", "消費税", "税", "增值税", "부가세", "부가가치세", "ภาษี", "thuế", "kdv", "ptu", "dph", "alv",
            "impuesto", "imposto", "impôt", "מע\"מ", "מע״מ", "מעמ",
        ],
        .tip: [
            "tip", "gratuity", "trinkgeld", "pourboire", "propina", "mancia", "fooi", "gorjeta", "чаевые",
            "チップ", "小费", "팁", "ทิป", "bahşiş", "napiwek", "טיפ",
        ],
        .service: [
            "service", "service charge", "servizio", "coperto", "cover charge", "serviço", "servicio",
            "bedienung", "サービス料", "服务费", "봉사료", "ค่าบริการ", "phí dịch vụ", "servis", "דמי שירות", "שירות",
        ],
        .discount: [
            "discount", "rabatt", "remise", "réduction", "descuento", "sconto", "korting", "desconto", "скидка",
            "割引", "値引", "折扣", "优惠", "할인", "ส่วนลด", "giảm giá", "indirim", "rabat", "sleva", "coupon",
            "promo", "voucher", "off", "הנחה", "הנחת",
        ],
        .payment: [
            "cash", "card", "visa", "mastercard", "master card", "amex", "american express", "maestro",
            "change", "rückgeld", "wechselgeld", "bar gegeben", "barzahlung", "kartenzahlung", "girocard",
            "ec-karte", "monnaie", "rendu", "espèces", "carte bancaire", "carte bleue", "cb", "efectivo",
            "cambio", "tarjeta", "contanti", "resto", "bancomat", "contant", "wisselgeld", "наличные", "сдача",
            "お釣り", "お預り", "お預かり", "現金", "クレジット", "现金", "找零", "거스름돈", "현금", "카드",
            "เงินสด", "เงินทอน", "tiền mặt", "tiền thừa", "nakit", "para üstü", "gotówka", "reszta",
            "tendered", "paid", "payment", "auth", "approval", "contactless", "debit", "credit",
            "מזומן", "אשראי", "כרטיס", "ישראכרט", "ויזה", "מאסטרקארד", "אמריקן אקספרס", "דיינרס", "סיבוס", "תן ביס",
            "עודף", "שולם",
            "支払", "残高", "電子マネー",
        ],
    ]

    /// Words saying the tax is already inside the prices.
    private static let includedMarkers = [
        "incl", "inkl", "enthalten", "included", "inclus", "incluido", "incluida", "incluso", "inclusa",
        "inbegrepen", "内", "込", "포함", "รวมภาษี", "bao gồm", "dahil",
    ]

    /// The kind of line whose keyword appears first (a longer keyword wins a tie): "Subtotal" is a
    /// subtotal, "MwSt gesamt" a tax line, "Total incl. VAT" a total.
    static func classify(_ label: String) -> LineCategory? {
        var best: (category: LineCategory, start: Int, length: Int)?
        for (category, keyword) in labelKeywords {
            guard let start = position(of: keyword, in: label) else { continue }
            let length = keyword.count
            if best == nil || start < best!.start || (start == best!.start && length > best!.length) {
                best = (category, start, length)
            }
        }
        return best?.category
    }

    /// Every keyword written as labels are ("סך הכל" → "סךהכל", as on a spaced-out receipt), worked out once.
    private static let labelKeywords: [(category: LineCategory, keyword: String)] = LineCategory.allCases.flatMap { category in
        (keywords[category] ?? []).map { (category, label(of: $0)) }
    }

    private static func containsAny(_ label: String, _ words: [String]) -> Bool {
        words.contains { position(of: normalized($0), in: label) != nil }
    }

    /// Where `keyword` starts in `label`. Latin keywords match whole words only ("tip" is not in
    /// "tipsy"); other scripts match anywhere.
    private static func position(of keyword: String, in label: String) -> Int? {
        if let regex = wordPatterns[keyword] {
            guard let match = regex.firstMatch(in: label, range: NSRange(label.startIndex..., in: label)),
                  let range = Range(match.range, in: label)
            else { return nil }
            return label.distance(from: label.startIndex, to: range.lowerBound)
        }
        guard let range = label.range(of: keyword) else { return nil }
        return label.distance(from: label.startIndex, to: range.lowerBound)
    }

    /// Whole-word patterns for every Latin keyword, compiled once.
    private static let wordPatterns: [String: NSRegularExpression] = {
        var patterns: [String: NSRegularExpression] = [:]
        for word in keywords.values.flatMap({ $0 }) + includedMarkers {
            let keyword = normalized(word)
            guard keyword.unicodeScalars.allSatisfy({ $0.isASCII }), patterns[keyword] == nil else { continue }
            let pattern = "(?<![a-z])" + NSRegularExpression.escapedPattern(for: keyword) + "(?![a-z])"
            patterns[keyword] = try? NSRegularExpression(pattern: pattern)
        }
        return patterns
    }()

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
    }

    // MARK: Amounts

    /// A token that looks like an amount: its digits and separators, and whether it was negative.
    struct MoneyToken: Equatable {
        var core: String
        var negative: Bool
        /// Written with a currency sign or word: "¥670", "1,200円", "EUR 12.50" (attached).
        var marked = false
    }

    /// Currency words that may be attached to an amount ("1,200円", "Rp25.000", "12,50zł").
    private static let currencyWords: Set<String> = [
        "円", "元", "원", "บาท", "zł", "Kč", "Ft", "лв", "RMB", "Rp", "RM", "Rs", "kr", "Kr", "lei", "Fr", "đ",
        // "¥" in large print is often read as "Y".
        "Y",
    ]

    /// Every amount-like token in a line, left to right: "12,50", "€8.00", "-2.00", "3.50-", "(1.20)",
    /// "12.50EUR". Percentages, times, dates and codes with letters inside are not amounts.
    static func moneyTokens(in text: String) -> [MoneyToken] {
        joiningSpacedAmounts(text).split(whereSeparator: \.isWhitespace).compactMap { moneyToken(String($0)) }
    }

    /// "¥3, 860", "¥ 3,860", "¥3，860" and "¥3 860" as read from wide type → "¥3,860".
    static func joiningSpacedAmounts(_ text: String) -> String {
        text.replacingOccurrences(of: #"\\(?=\s*\d)"#, with: "¥", options: .regularExpression)
            .replacingOccurrences(of: #"(?<=\d)[，、](?=\s*\d{3}(?!\d))"#, with: ",", options: .regularExpression)
            .replacingOccurrences(of: #"(?<=\d)．(?=\d)"#, with: ".", options: .regularExpression)
            .replacingOccurrences(of: #"(?<=[¥￥$€£₩฿])\s+(?=\d)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?<=\d[,.])\s+(?=\d{3}(?!\d))"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?<=[¥￥]\d{1,3})\s+(?=\d{3}(?!\d))"#, with: ",", options: .regularExpression)
    }

    static func moneyToken(_ token: String) -> MoneyToken? {
        guard !token.contains("%"),
              let first = token.firstIndex(where: { $0.isASCII && $0.isNumber }),
              let last = token.lastIndex(where: { $0.isASCII && $0.isNumber })
        else { return nil }
        let core = String(token[first...last])
        guard core.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == "." || $0 == "," || $0 == "'" }) else { return nil }
        let prefix = token[..<first]
        let suffix = token[token.index(after: last)...]
        guard prefix.count <= 4, suffix.count <= 4 else { return nil }
        // Letters around the number must be a currency ("EUR12.50", "1,200円") or, after it, a VAT class
        // ("12.50A"). Anything else makes it something other than an amount: "x2", "A12", "9日", "330ml".
        let prefixLetters = String(prefix.filter(\.isLetter))
        let suffixLetters = String(suffix.filter(\.isLetter))
        let prefixCurrency = isCurrencyWord(prefixLetters)
        let suffixCurrency = isCurrencyWord(suffixLetters)
        guard prefixLetters.isEmpty || prefixCurrency else { return nil }
        let vatClass = suffixLetters.count == 1 && suffixLetters.first.map { $0.isASCII && $0.isUppercase } == true
        guard suffixLetters.isEmpty || suffixCurrency || vatClass else { return nil }
        let marked = prefixCurrency || suffixCurrency
            || prefix.contains(where: \.isCurrencySymbol) || suffix.contains(where: \.isCurrencySymbol)
        // "¥520-": in Japan a dash after a yen amount just closes it.
        let yenClosed = (prefix.contains("¥") || prefix.contains("￥")) && (suffix == "-" || suffix == "−")
        let negative = prefix.contains("-") || prefix.contains("−") || ((suffix.contains("-") || suffix.contains("−")) && !yenClosed)
            || (prefix.contains("(") && suffix.contains(")"))
        return MoneyToken(core: core, negative: negative, marked: marked)
    }

    private static func isCurrencyWord(_ letters: String) -> Bool {
        guard !letters.isEmpty else { return false }
        return currencyWords.contains(letters) || (letters.count == 3 && letters == letters.uppercased() && currencyCodes.contains(letters))
    }

    /// How a receipt writes its amounts.
    struct NumberStyle: Equatable {
        /// "." or ",".
        var decimalSeparator: Character
        /// Decimals printed on prices: the currency's, or 0 when prices are printed in whole units
        /// (yen, or "25.000" rupiah).
        var decimals: Int
        /// Whole-unit prices on this receipt carry a currency sign ("¥2,500"), so a bare "312" is a room
        /// or ticket number, not a price.
        var marksRequired = false

        static func detect(_ tokens: [MoneyToken], currencyDigits: Int) -> NumberStyle {
            let marksRequired = marksRequired(tokens)
            guard currencyDigits > 0 else { return NumberStyle(decimalSeparator: ".", decimals: 0, marksRequired: marksRequired) }
            var dots = 0
            var commas = 0
            for token in tokens {
                guard let separator = token.core.lastIndex(where: { $0 == "." || $0 == "," }) else { continue }
                let after = token.core.distance(from: token.core.index(after: separator), to: token.core.endIndex)
                guard after == currencyDigits else { continue }
                if token.core[separator] == "." { dots += 1 } else { commas += 1 }
            }
            if dots + commas == 0 {
                return NumberStyle(decimalSeparator: ".", decimals: 0, marksRequired: marksRequired)
            }
            return NumberStyle(decimalSeparator: commas > dots ? "," : ".", decimals: currencyDigits)
        }

        /// Prices are written with a sign when most of them are: then a bare "312" is a room number.
        static func marksRequired(_ tokens: [MoneyToken]) -> Bool {
            let marked = tokens.filter(\.marked).count
            let bare = tokens.filter { !$0.marked && $0.core.filter(\.isNumber).count >= 3 }.count
            return marked >= 2 && marked >= bare
        }

        /// The token in minor units, or nil when it isn't an amount in this style ("12" when prices
        /// have cents, "12.10.26", "1.2345").
        func value(_ token: MoneyToken, scale: Int64) -> Int64? {
            let core = token.core
            var integerPart = Substring(core)
            var fraction = Substring("")
            if decimals > 0 {
                guard let separator = core.lastIndex(where: { $0 == "." || $0 == "," || $0 == "'" }),
                      core[separator] == decimalSeparator
                else { return nil }
                integerPart = core[..<separator]
                fraction = core[core.index(after: separator)...]
                guard fraction.count == decimals, fraction.allSatisfy(\.isNumber) else { return nil }
            }
            guard let whole = Self.groupedInteger(integerPart) else { return nil }
            // In whole units (yen, won, rupiah) a bare "1", "9" or "10" is a count, a day or a seat, not a
            // price; real prices there have three digits or a currency sign.
            if decimals == 0 && !token.marked && (marksRequired || core.filter(\.isNumber).count < 3) { return nil }
            // A long run of digits with neither sign nor grouping ("AK 291135") is a ticket or slip number:
            // amounts that large are printed "¥291,135".
            if decimals == 0 && !token.marked && core.count >= 6 && core.allSatisfy(\.isNumber) { return nil }
            let fractionValue = Int64(fraction) ?? 0
            let minor: Int64
            if decimals > 0 {
                // Printed decimals equal the currency's, so the digits are minor units already.
                minor = whole * scale + fractionValue
            } else {
                minor = whole * scale
            }
            return token.negative ? -minor : minor
        }

        /// "1.234", "1,234", "1'234", "1234" → 1234; nil for bad grouping like "12.10".
        static func groupedInteger(_ text: Substring) -> Int64? {
            if text.isEmpty { return 0 }
            let groups = text.split(separator: ",", omittingEmptySubsequences: false)
                .flatMap { $0.split(separator: ".", omittingEmptySubsequences: false) }
                .flatMap { $0.split(separator: "'", omittingEmptySubsequences: false) }
            guard groups.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
            if groups.count > 1 {
                guard (1...3).contains(groups[0].count), groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
            }
            let digits = groups.joined()
            guard digits.count <= 13 else { return nil }
            return Int64(digits)
        }
    }

    // MARK: Names and quantities

    private static let currencyCodes = Set(Locale.commonISOCurrencyCodes)

    private static let unitWords: Set<String> = [
        "kg", "g", "gr", "lb", "lbs", "l", "ml", "cl", "pcs", "pc", "st", "stk", "ea",
        "ליחידה", "יחידה", "יח", "יח'", "ק\"ג", "ק״ג", "לק\"ג", "לק״ג", "קג", "לקג",
    ]

    /// The words of a line without its amounts, quantities, unit prices, codes and VAT classes.
    static func cleanName(_ text: String) -> String {
        let tokens = withoutTaxNotes(text).split(whereSeparator: \.isWhitespace).map(String.init)
        var kept: [String] = []
        for token in tokens {
            let lower = token.lowercased()
            if moneyToken(token) != nil { continue }
            // "19%", "EUR/kg" go; a name with a percentage in it ("גב.סקי%5לבנה", 5% cheese) stays.
            if token.contains("/") || (token.contains("%") && token.filter(\.isLetter).count < 2) { continue }
            if ["x", "×", "*", "@", "-", "–", "—", "=", ":"].contains(lower) { continue }
            if lower.range(of: #"^\d{1,3}[x×*@]$"#, options: .regularExpression) != nil { continue }
            if unitWords.contains(lower.trimmingCharacters(in: .punctuationCharacters)) { continue }
            if token.count == 3, token == token.uppercased(), token.allSatisfy(\.isLetter), currencyCodes.contains(token) { continue }
            if token.allSatisfy({ $0.isCurrencySymbol }) { continue }
            kept.append(token)
        }
        // A trailing single letter is a VAT class ("A", "B"); a leading 4+ digit number an article code.
        if let last = kept.last, last.count == 1, last.first?.isUppercase == true { kept.removeLast() }
        if let first = kept.first, first.count >= 4, first.allSatisfy(\.isNumber) { kept.removeFirst() }
        let joined = kept.joined(separator: " ")
        return joined.trimmingCharacters(in: CharacterSet(charactersIn: " .:*-–—_#=•·").union(.whitespaces))
    }

    /// "2 x Beer", "Beer 2 x 3.50", "@278x 2", "2x", "2 Beer" → 2; otherwise 1.
    static func quantity(in text: String) -> Int {
        for pattern in [#"@\s*\d[\d,.]*\s*[x×]\s*(\d{1,3})(?!\d)"#, #"^\s*(\d{1,3})\s*[x×*]\s"#, #"(?<![\d.,])(\d{1,3})\s*[x×@]\s*\d"#,
                        #"\d[.,]\d+\s*[x×]\s*(\d{1,3})(?![\d.,])"#, #"^\s*(\d{1,2})\s+\p{L}"#] {
            if let value = firstCapture(pattern, in: text).flatMap(Int.init), (1...999).contains(value) {
                return value
            }
        }
        return 1
    }

    /// A line that only says "2 x 1,49": the quantity of the item above.
    static func quantityOnly(_ text: String) -> Int? {
        firstCapture(#"^\s*(\d{1,3})\s*[x×*@]\s*\S+\s*$"#, in: text).flatMap(Int.init)
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }

    private static func letterCount(_ text: String) -> Int {
        text.filter(\.isLetter).count
    }

    // MARK: Currency and date

    private static let symbolCurrencies: [(symbol: String, currency: CurrencyCode)] = [
        ("€", "EUR"), ("£", "GBP"), ("¥", "JPY"), ("￥", "JPY"), ("₩", "KRW"), ("฿", "THB"), ("₫", "VND"),
        ("₹", "INR"), ("₺", "TRY"), ("₴", "UAH"), ("₽", "RUB"), ("₪", "ILS"), ("₱", "PHP"), ("R$", "BRL"),
    ]

    /// Written currencies that only count right next to a number ("1,200円", "350 บาท", "12,50 zł").
    private static let wordCurrencies: [(word: String, currency: CurrencyCode)] = [
        ("円", "JPY"), ("元", "CNY"), ("원", "KRW"), ("บาท", "THB"), ("zł", "PLN"), ("Kč", "CZK"), ("Ft", "HUF"),
        ("RMB", "CNY"), ("лв", "BGN"), ("ש\"ח", "ILS"), ("ש״ח", "ILS"),
    ]

    /// The currency the receipt is written in: the most frequent code or symbol. "$" alone says nothing
    /// (it is used by dozens of currencies), so it never decides.
    static func detectCurrency(_ rows: [ReceiptRow]) -> CurrencyCode? {
        let known = Set(Locale.commonISOCurrencyCodes)
        var votes: [CurrencyCode: Int] = [:]
        for row in rows {
            let text = row.text
            let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
            for (index, token) in tokens.enumerated() {
                // "EUR 12.50", "12.50 EUR", "EUR12.50", "12.50EUR"
                let letters = token.filter { $0.isLetter }
                if letters.count == 3, letters == letters.uppercased(), known.contains(letters) {
                    let attached = moneyToken(token) != nil
                    let neighbour = [index - 1, index + 1].contains { tokens.indices.contains($0) && moneyToken(tokens[$0]) != nil }
                    if attached || neighbour { votes[letters, default: 0] += 1 }
                }
            }
            for (symbol, currency) in symbolCurrencies where text.contains(symbol) {
                votes[currency, default: 0] += text.components(separatedBy: symbol).count - 1
            }
            for (word, currency) in wordCurrencies {
                let escaped = NSRegularExpression.escapedPattern(for: word)
                let pattern = #"(\d\s?"# + escaped + #"(?!\p{L}))|((?<!\p{L})"# + escaped + #"\s?\d)"#
                if let regex = try? NSRegularExpression(pattern: pattern) {
                    let count = regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
                    if count > 0 { votes[currency, default: 0] += count }
                }
            }
        }
        // "¥" is also the yuan: when the receipt says 元 or RMB, it is.
        if let yen = votes["JPY"], votes["CNY"] != nil {
            votes["CNY", default: 0] += yen
            votes["JPY"] = nil
        }
        return votes.max { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }?.key
    }

    /// The first date printed on the receipt. Times on their own ("12:30") are ignored, and so are
    /// dates more than two years back or in the future.
    static func detectDate(_ rows: [ReceiptRow], now: Date) -> Date? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
        for row in rows {
            let text = row.text
            for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let date = match.date, let range = Range(match.range, in: text) else { continue }
                let found = text[range]
                guard found.contains(where: { "./-年".contains($0) }) || found.contains(where: \.isLetter) else { continue }
                guard date <= now.addingTimeInterval(2 * 86_400), date >= now.addingTimeInterval(-730 * 86_400) else { continue }
                return date
            }
        }
        return nil
    }
}
