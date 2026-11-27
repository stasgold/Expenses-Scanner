import Foundation
import Testing
@testable import ExpensesScanner

/// Receipt rows from text: one line per row, two or more spaces between the pieces the recogniser
/// would return separately (name … price).
func receiptRows(_ text: String) -> [ReceiptRow] {
    text.split(separator: "\n").enumerated().map { index, line in
        let pieces = line.components(separatedBy: "  ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return ReceiptRow(fragments: pieces.enumerated().map { column, piece in
            OCRFragment(text: piece, box: OCRBox(x: 0.05 + Double(column) * 0.3, y: 0.02 + Double(index) * 0.04, width: 0.25, height: 0.025))
        })
    }
}

struct ReceiptParserTests {
    private let now: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(year: 2026, month: 10, day: 9, hour: 12))!
    }()

    private func parse(_ text: String, currency: CurrencyCode = "USD") -> ParsedReceipt {
        ReceiptParser.parse(receiptRows(text), currency: currency, now: now)
    }

    private func items(_ receipt: ParsedReceipt) -> [String] {
        receipt.items.map { "\($0.name)=\($0.amount)" + ($0.quantity > 1 ? "×\($0.quantity)" : "") }
    }

    @Test func americanRestaurantAddsTaxAndTip() {
        let receipt = parse("""
        THE CORNER BISTRO
        123 Main St, Springfield
        Date: 10/08/2026  7:42 PM
        2  Burger  25.00
        Caesar Salad  12.50
        Iced Tea  3.50
        Subtotal  41.00
        Tax  3.59
        Tip  8.00
        Total  52.59
        VISA ****1234  52.59
        """)
        #expect(receipt.merchant == "THE CORNER BISTRO")
        #expect(items(receipt) == ["Burger=2500×2", "Caesar Salad=1250", "Iced Tea=350"])
        #expect(receipt.subtotal == 4100)
        #expect(receipt.tax == 359)
        #expect(receipt.taxIncluded == false)
        #expect(receipt.tip == 800)
        #expect(receipt.total == 5259)
        #expect(receipt.mismatch == 0)
        #expect(receipt.currency == nil)
        #expect(receipt.date != nil)
    }

    @Test func germanSupermarketWithCommaDecimalsAndIncludedVAT() {
        let receipt = parse("""
        REWE Markt GmbH
        Bio Vollmilch  1,19 A
        Bananen
        0,845 kg x 1,99 EUR/kg  1,68 A
        Coca Cola 1,5L  2,98 A
        2 x 1,49
        Pfand  0,50 A
        Rabatt  -0,30 A
        SUMME EUR  6,05
        Bar  10,00
        Rückgeld  3,95
        davon MwSt 19%  0,97
        """, currency: "USD")
        #expect(receipt.currency == "EUR")
        #expect(receipt.merchant == "REWE Markt GmbH")
        #expect(items(receipt) == ["Bio Vollmilch=119", "Bananen=168", "Coca Cola=298×2", "Pfand=50"])
        #expect(receipt.discount == 30)
        #expect(receipt.total == 605)
        #expect(receipt.tax == 97)
        #expect(receipt.taxIncluded)
        #expect(receipt.mismatch == 0)
    }

    @Test func japaneseConvenienceStoreInYen() {
        let receipt = parse("""
        ローソン 渋谷店
        おにぎり 鮭  ¥150
        緑茶  ¥140
        サンドイッチ  ¥380
        小計  ¥670
        (内消費税等 8%  ¥49)
        合計  ¥670
        お預り  ¥1,000
        お釣り  ¥330
        """, currency: "EUR")
        #expect(receipt.currency == "JPY")
        #expect(items(receipt) == ["おにぎり 鮭=150", "緑茶=140", "サンドイッチ=380"])
        #expect(receipt.subtotal == 670)
        #expect(receipt.tax == 49)
        #expect(receipt.taxIncluded)
        #expect(receipt.total == 670)
        #expect(receipt.mismatch == 0)
    }

    @Test func thaiRestaurantAddsServiceAndVAT() {
        let receipt = parse("""
        Baan Thai Restaurant
        Pad Thai  180.00
        Tom Yum Goong  250.00
        2 x Singha  240.00
        Sub Total  670.00
        Service Charge 10%  67.00
        VAT 7%  51.59
        Total  788.59
        Cash  1,000.00
        Change  211.41
        """, currency: "THB")
        #expect(items(receipt) == ["Pad Thai=18000", "Tom Yum Goong=25000", "Singha=24000×2"])
        #expect(receipt.subtotal == 67000)
        #expect(receipt.service == 6700)
        #expect(receipt.tax == 5159)
        #expect(receipt.taxIncluded == false)
        #expect(receipt.total == 78859)
        #expect(receipt.mismatch == 0)
    }

    @Test func italianTrattoriaWithCoverChargeAndThousands() {
        let receipt = parse("""
        Trattoria da Mario
        Coperto  2  6,00
        Bistecca fiorentina  1.234,50
        Vino della casa  18,00
        Totale  1.258,50
        """, currency: "EUR")
        #expect(items(receipt) == ["Bistecca fiorentina=123450", "Vino della casa=1800"])
        #expect(receipt.service == 600)
        #expect(receipt.total == 125_850)
        #expect(receipt.mismatch == 0)
    }

    @Test func totalOnItsOwnLineAndAnUnlabelledDiscount() {
        let receipt = parse("""
        Pub
        Beer 2 x 3.50  7.00
        Nachos  9.00
        Happy hour  -2.00
        TOTAL
        14.00
        """)
        #expect(items(receipt) == ["Beer=700×2", "Nachos=900"])
        #expect(receipt.discount == 200)
        #expect(receipt.total == 1400)
        #expect(receipt.mismatch == 0)
    }

    /// A Japanese train ticket receipt: only the two ¥ amounts are prices. Ticket counts, the day of
    /// the month and other small numbers printed beside the text are not.
    @Test func trainTicketReceiptKeepsOnlyRealPrices() {
        let receipt = parse("""
        取引内容：お買上  ¥8,360
        商場者：。（一種発券業務）  0
        1
        東京都内→京都市内  9
        取引内容：お買上  ¥4,960
        商品名：自由席券  1
        9日東京・品川→京都  10
        """, currency: "EUR")
        #expect(receipt.currency == "JPY")
        #expect(receipt.items.map(\.amount) == [8360, 4960])
        #expect(receipt.items.map(\.name) == ["取引内容：お買上", "取引内容：お買上"])
    }

    /// A bare one- or two-digit number may be a count or a seat as easily as a price, so it is left out,
    /// unless the total is short by exactly that much.
    @Test func shortBareNumbersArePricesOnlyWhenTheTotalSaysSo() {
        let receipt = parse("""
        おにぎり  150
        ガム  98
        袋  3
        合計  248
        """, currency: "JPY")
        #expect(items(receipt) == ["おにぎり=150", "ガム=98"])
        #expect(receipt.total == 248)
        #expect(receipt.mismatch == 0)

        let seat = parse("""
        おにぎり  150
        テーブル  9
        合計  300
        """, currency: "JPY")
        #expect(items(seat) == ["おにぎり=150"])
        #expect(seat.mismatch == 150)
    }

    /// A 7-Eleven receipt: "小 計" and "合 計" spaced out, one subtotal and tax per rate added on top,
    /// "¥" only on the summary lines, "@278x 2" quantities and a ¥4 bag. Read from a real receipt photo.
    @Test func japaneseConvenienceStoreWithTaxPerRate() {
        let receipt = parse("""
        セブン-イレブン
        京都東洞院七条店
        電話：075-000-0000  レジ#1
        2026年10月10日(土) 17:10  責625
        領 収 書
        こだわりたまごサンド
        @278x 2  *556
        プレミアムフレッシュバナナ  *228
        手巻ツナマヨネーズ  *182
        手巻炭火焼銀しゃけ  *198
        アサヒ ゴールド 350ml
        @207x 2  414
        バイオ50レジ袋大1枚  4
        小 計（税抜 8%）  ¥1,164
        消費税等（ 8%）  ¥93
        小 計（税抜10%）  ¥418
        消費税等（10%）  ¥41
        合 計  ¥1,716
        (税率 8%対象  ¥1,257)
        (税率10%対象  ¥459)
        (内消費税等 8%  ¥93)
        (内消費税等10%  ¥41)
        Suica支払  ¥1,716
        お買上明細は上記のとおりです。
        [*]マークは軽減税率対象です。
        Suica番号  JE***********0000
        Suica残高  ¥2,079
        """, currency: "EUR")
        #expect(receipt.currency == "JPY")
        #expect(receipt.merchant == "セブン-イレブン")
        #expect(items(receipt) == [
            "こだわりたまごサンド=556×2", "プレミアムフレッシュバナナ=228", "手巻ツナマヨネーズ=182", "手巻炭火焼銀しゃけ=198",
            "アサヒ ゴールド 350ml=414×2", "バイオ50レジ袋大1枚=4",
        ])
        #expect(receipt.subtotal == 1582)
        #expect(receipt.tax == 134)
        #expect(receipt.taxIncluded == false)
        #expect(receipt.total == 1716)
        #expect(receipt.mismatch == 0)
    }

    /// A hotel folio: the amount due is printed first, the items in a dated table below it with the card
    /// payment among them, and room and guest numbers all over. Read from a real receipt photo.
    @Test func hotelFolioWithTheTotalAtTheTop() {
        let receipt = parse("""
        RECEIPT
        MR./MS. Alex Morgan
        AMOUNT DUE  ¥17,500
        (consumption tax  ¥1,590)
        Paid by Credit,CREDIT CARD
        Hotel Sakura Garden
        TEL:03-0000-0000
        Trx#:000000A000000000  2026/10/09 10:53
        Room No.: 214
        MR./MS. : ALEX MORGAN
        PAX  : 1
        PERIOD  : 10/3/2026 - 10/9/2026
        Usage Details
        Mr./Ms.  ALEX MORGAN
        Room  214
        Person  1
        Arrive  10/3/2026
        Departure  10/9/2026
        Date  Description / Charge
        2026/10/03  BREAKFAST  ¥2,500
        2026/10/04  BREAKFAST  ¥2,500
        2026/10/05  BREAKFAST  ¥2,500
        2026/10/06  BREAKFAST  ¥2,500
        2026/10/07  BREAKFAST  ¥2,500
        2026/10/08  CREDIT CARD  -¥17,500
        2026/10/08  BREAKFAST  ¥5,000
        Total  ¥17,500
        (10%Taxable ¥17,500 Includes JCT  ¥1,590)
        * Eligible for the reduced tax rate
        # Nontaxable
        ! Other category
        Example Hospitality Co., Ltd.
        Registrated Number T0000000000000
        Trx#:000000A000000000  2026/10/09 10:53
        """, currency: "EUR")
        #expect(receipt.currency == "JPY")
        #expect(receipt.merchant == "Hotel Sakura Garden")
        #expect(items(receipt) == ["BREAKFAST=2500", "BREAKFAST=2500", "BREAKFAST=2500", "BREAKFAST=2500", "BREAKFAST=2500", "BREAKFAST=5000"])
        #expect(receipt.total == 17_500)
        #expect(receipt.tax == 1590)
        #expect(receipt.taxIncluded)
        #expect(receipt.discount == 0)
        #expect(receipt.mismatch == 0)
    }

    /// A card slip from a ticket machine: two columns per line, the amount written "¥520-" (the dash
    /// closes it) beside slip and approval numbers, and no items. Read from a real slip photo.
    @Test func cardSlipWithOnlyTheAmountCharged() {
        let receipt = parse("""
        近畿日本鉄道  クレジットご利用控
        ※この控は大切に保管してください。払戻
        時は購入時のクレジットカードが必要です。
        CARD-UFJカード  99664
        会員番号  455743******0000  IC
        お取扱日  2026/10/13  14:54:00
        利用金額  ¥520-  伝票番号  04320
        承認番号  0000000  処理通番  028656
        有効期限  XX/XX  取扱区分  一括
        商品区分  乗車券等  取引内容  お買上
        ARC00 ATC00D1 No00
        A0000000031010
        Visa Credit  近鉄奈良187
        """, currency: "EUR")
        #expect(receipt.currency == "JPY")
        #expect(receipt.merchant == "近畿日本鉄道")
        #expect(receipt.items.isEmpty)
        #expect(receipt.total == 520)
        #expect(receipt.discount == 0)
    }

    /// A contactless sales slip: bilingual labels, the shop named after "加盟店名", slip, terminal and
    /// approval numbers in a table, and the amount printed spaced out. Read from a real slip photo.
    @Test func salesSlipKeepsOnlyTheAmountCharged() {
        let receipt = parse("""
        CARDNET
        [コンタクトレス売上票]
        CONTACTLESS SALES SLIP
        加盟店名 ゴウラエキ
        MERCHANT 0465-00-0000
        ご利用日DATE 2026/10/15 09:34:25
        カード番号CARD NO.  Contactless IC
        466787XXXXXX0000
        伝票番号  有効期限  取引内容
        76415  XX年XX月  売上
        SLIP NO.  EXP DATE  TRAN TYPE
        支払区分  取扱区分  商品区分
        一括  110
        PMT TYPE  COM CODE
        端末番号TERMINAL00000-000-00000
        カード会社  MUFGカード  (105)
        CARD COMPANY
        承認番号APPROVAL CODE  453424
        処理通番TRAN NO.  321247
        金額AMOUNT
        ¥3, 860
        合計金額  ¥3,860
        TOTAL AMOUNT
        ご案内
        ご利用ありがとうございました。
        ARC00 ATC0015 No00  *2a996640000*
        A0000000031010
        売場SALES COUNTER  係員CLERK
        お客様控 CUSTOMER COPY
        """, currency: "EUR")
        #expect(receipt.currency == "JPY")
        #expect(receipt.merchant == "ゴウラエキ")
        #expect(receipt.items.isEmpty)
        #expect(receipt.discount == 0)
        #expect(receipt.total == 3860)
    }

    /// The big total on a slip misread ("¥3," lost under the issuer's stamp): the amount printed with a
    /// sign elsewhere on the slip wins over it.
    @Test func aMisreadTotalOnASlipGivesWayToTheAmountWithASign() {
        let receipt = parse("""
        CONTACTLESS SALES SLIP
        加盟店名 ゴウラエキ
        伝票番号  76415
        承認番号APPROVAL CODE  453424
        金額AMOUNT  ¥3, 860
        合計金額  860
        TOTAL AMOUNT
        """, currency: "JPY")
        #expect(receipt.items.isEmpty)
        #expect(receipt.total == 3860)
    }

    /// A slip as the camera sees it: the amounts printed large and spaced out, half a line above their
    /// labels so they land on rows of their own, and the yen sign misread. The layout still pairs each
    /// label with the amount to its right.
    @Test func theAmountBesideATotalLabelIsReadByWhereItSits() {
        func piece(_ text: String, x: Double, y: Double, width: Double = 0.2, height: Double = 0.02) -> OCRFragment {
            OCRFragment(text: text, box: OCRBox(x: x, y: y, width: width, height: height))
        }
        let rows = LineGrouper.rows([
            piece("CREDIT CARD SALES SLIP", x: 0.1, y: 0.10, width: 0.6),
            piece("加盟店名", x: 0.1, y: 0.14),
            piece("ハコネカイゾクセン", x: 0.35, y: 0.14, width: 0.4),
            piece("承認番号APPROVAL CODE", x: 0.1, y: 0.50, width: 0.5),
            piece("445533", x: 0.75, y: 0.50, width: 0.15),
            piece("処理通番TRAN NO.", x: 0.1, y: 0.53, width: 0.4),
            piece("373562", x: 0.75, y: 0.53, width: 0.15),
            piece("羊2,", x: 0.62, y: 0.555, width: 0.1, height: 0.018),
            piece("5 0 0", x: 0.74, y: 0.555, width: 0.14, height: 0.018),
            piece("金額AMOUNT", x: 0.1, y: 0.575, width: 0.25),
            piece("羊2，", x: 0.55, y: 0.60, width: 0.15, height: 0.04),
            piece("500", x: 0.72, y: 0.60, width: 0.2, height: 0.04),
            piece("合計金額", x: 0.1, y: 0.625, height: 0.04),
            piece("TOTAL AMOUNT", x: 0.1, y: 0.67, width: 0.3),
        ])
        let receipt = ReceiptParser.parse(rows, currency: "JPY", now: now)
        #expect(receipt.merchant == "ハコネカイゾクセン")
        #expect(receipt.items.isEmpty)
        #expect(receipt.total == 2500)
    }

    /// An admission ticket: one price, no total, and the ticket number printed where a price would be.
    @Test func aTicketNumberIsNotAPrice() {
        let receipt = parse("""
        シーキャンドル昇塔券
        &コッキング苑ナイト  大人
        利用年月日
        2026/10/22
        Adults  ¥1,100
        AK  291135
        """, currency: "EUR")
        #expect(receipt.currency == "JPY")
        #expect(receipt.merchant == "シーキャンドル昇塔券")
        #expect(receipt.items.map(\.amount) == [1100])
    }

    /// A museum ticket: the price printed first with a note that tax is included, no total line, and a
    /// long ticket number at the bottom.
    @Test func aPriceWithATaxIncludedNoteIsAnItem() {
        let receipt = parse("""
        MUSEUM CONTEMPORARY TOKYO
        OF  ART
        東京都現代美術館
        公益財団法人東京都歴史文化財団
        登録番号:T0000000000000
        [領 収 書]  2026年10月24日 12:49
        多田美波×共時的星叢
        大人
        Adult
        ¥3,000  (税込)消費税率10%
        MOTコレクション
        MOT Collection
        2026.9.19-2027.1.6
        012026102400171  クレジット タッチ決 チケット発券端末01
        通常
        """, currency: "EUR")
        #expect(receipt.currency == "JPY")
        #expect(items(receipt) == ["Adult=3000"])
        #expect(receipt.tax == 0)
    }

    /// A Hebrew supermarket receipt: read right to left (price on the left), article codes, weighed items
    /// ("1.578 ק"ג x 19.90"), deposit notes, promotions as negative lines and a spaced-out "ל ת ש ל ו ם".
    /// Lines are written here as they sit on the paper, left to right; the grouper puts them in reading order.
    @Test func hebrewSupermarketReadRightToLeft() {
        let pieces = receiptRows("""
        שופרסל בע"מ
        046474374
        520022732  ח.צ. 0557652476 עוסק מורשה
        02159031033635  חשבונית / קבלה
        לתשלום  תאור  קוד
        10.90  בזיליקום 100 גרם (  7296073516194
        גב.סקי%5לבנה מעודנת2  2824640
        11.74  ליחידה  5.87 x 2
        עוף שלם טרי ארוז דיל  1303016
        31.40  לק"ג  19.90 x ק"ג  1.578
        עגבניות מגי ארוז  7290019600077
        22.59  לק"ג  18.90 x ק"ג  1.195
        52.90  P.C.קברנה סוביניון  8802895
        המחיר כולל פיקדון אריזה זכר בסך 0.30
        52.90  מרלו 750 P.C מ"ל  8802291
        המחיר כולל פיקדון אריזה זכר בסך 0.30
        -15.80  89.40ב2 פקדון יינות P.C לבנים/
        עגבניה מגי ארוזה (ק)  7290101501237
        24.95  לק"ג  18.90 x ק"ג  1.320
        בצל יבש  480
        11.86  לק"ג  4.90 x ק"ג  2.420
        -2.42  קטיף 3.90 בצל יבש
        תפוז למיץ ברשת  964348
        17.78  לק"ג  7.90 x ק"ג  2.250
        -4.51  קטיף 5.90 תפוז למיץ ברשת
        שקית קופה  7296073271260
        0.30N  ליחידה  0.10 x 3
        214.59  ל ת ש ל ו ם
        שולם:
        100.00  ש50 קופון סיבוס .ע
        114.59  ישראכרט
        בקניה זו חסכת 22.73 ש"ח
        """).flatMap(\.fragments)
        let receipt = ReceiptParser.parse(LineGrouper.rows(pieces), currency: "EUR", now: now)
        #expect(receipt.currency == "ILS")
        #expect(receipt.merchant == "שופרסל בע\"מ")
        #expect(receipt.items.map(\.amount) == [1090, 1174, 3140, 2259, 5290, 5290, 2495, 1186, 1778, 30])
        #expect(receipt.items[1].quantity == 2)
        #expect(receipt.items[2].name == "עוף שלם טרי ארוז דיל")
        #expect(receipt.items.last?.name == "שקית קופה")
        #expect(receipt.items.last?.quantity == 3)
        #expect(receipt.discount == 2273)
        #expect(receipt.total == 21459)
        #expect(receipt.mismatch == 0)
    }

    @Test func rightToLeftLinesAreReadFromTheRight() {
        #expect(LineGrouper.isRightToLeft("בזיליקום 100 גרם"))
        #expect(LineGrouper.isRightToLeft("P.C.קברנה סוביניון"))
        #expect(!LineGrouper.isRightToLeft("Coffee 3.50"))
        #expect(!LineGrouper.isRightToLeft("10.90"))
        #expect(ReceiptParser.quantity(in: "5.87 x 2 ליחידה 11.74") == 2)
        #expect(ReceiptParser.quantity(in: "1.578 19.90 x ק\"ג לק\"ג 31.40") == 1)
    }

    @Test func amountsPrintedSpacedOutAreOneAmount() {
        #expect(ReceiptParser.moneyTokens(in: "¥3, 860").map(\.core) == ["3,860"])
        #expect(ReceiptParser.moneyTokens(in: "¥ 1,200").map(\.core) == ["1,200"])
        #expect(ReceiptParser.moneyTokens(in: "¥3，860").map(\.core) == ["3,860"])
        #expect(ReceiptParser.moneyTokens(in: "¥3 860").map(\.core) == ["3,860"])
        #expect(ReceiptParser.moneyTokens(in: "Y3,860") == [ReceiptParser.MoneyToken(core: "3,860", negative: false, marked: true)])
        #expect(ReceiptParser.moneyTokens(in: "2 x 3.50").map(\.core) == ["2", "3.50"])
    }

    @Test func totalAtTheTopWithItsLinesBelow() {
        let receipt = parse("""
        Invoice
        Amount due  60.00
        Spa  25.00
        Minibar  35.00
        """)
        #expect(items(receipt) == ["Spa=2500", "Minibar=3500"])
        #expect(receipt.total == 6000)
        #expect(receipt.mismatch == 0)
    }

    @Test func aBareNumberIsNotAPriceWhenPricesCarryTheSign() {
        let receipt = parse("""
        Room  312
        Tea  ¥450
        Cake  ¥600
        Total  ¥1,050
        """, currency: "JPY")
        #expect(items(receipt) == ["Tea=450", "Cake=600"])
        #expect(receipt.mismatch == 0)
    }

    @Test func aMissedLineShowsAsAMismatch() {
        let receipt = parse("""
        Coffee  3.50
        Total  7.70
        """)
        #expect(receipt.mismatch == 420)
    }

    @Test func nothingReadable() {
        let receipt = parse("""
        Thank you for your visit!
        www.example.com
        """)
        #expect(receipt.items.isEmpty)
        #expect(receipt.total == nil)
        #expect(receipt.mismatch == nil)
    }

    // MARK: Pieces

    @Test(arguments: [
        ("12.50", "12.50", false, false), ("€8.00", "8.00", false, true), ("-2.00", "2.00", true, false),
        ("3.50-", "3.50", true, false), ("(1.20)", "1.20", true, false), ("12.50EUR", "12.50", false, true),
        ("EUR12.50", "12.50", false, true), ("¥1,200", "1,200", false, true), ("1,200円", "1,200", false, true),
        ("12.50A", "12.50", false, false), ("Rp25.000", "25.000", false, true), ("¥520-", "520", false, true),
    ])
    func amountTokens(token: String, core: String, negative: Bool, marked: Bool) {
        #expect(ReceiptParser.moneyToken(token) == ReceiptParser.MoneyToken(core: core, negative: negative, marked: marked))
    }

    @Test(arguments: ["19%", "12:30", "A12", "x2", "10/08/2026", "Burger", "4/2", "9日", "330ml", "2枚", "No12"])
    func notAmounts(token: String) {
        #expect(ReceiptParser.moneyToken(token) == nil)
    }

    @Test func numberStyleIsDecidedPerReceipt() {
        let comma = ReceiptParser.NumberStyle.detect(["1,19", "2,98", "1.234,50"].compactMap(ReceiptParser.moneyToken), currencyDigits: 2)
        #expect(comma == ReceiptParser.NumberStyle(decimalSeparator: ",", decimals: 2))
        let dot = ReceiptParser.NumberStyle.detect(["1.19", "2.98", "1,234.50"].compactMap(ReceiptParser.moneyToken), currencyDigits: 2)
        #expect(dot == ReceiptParser.NumberStyle(decimalSeparator: ".", decimals: 2))
        // No cents anywhere: prices are whole units ("25.000" rupiah).
        let whole = ReceiptParser.NumberStyle.detect(["25.000", "120.000"].compactMap(ReceiptParser.moneyToken), currencyDigits: 2)
        #expect(whole.decimals == 0)

        let token = ReceiptParser.MoneyToken(core: "1.234,50", negative: false)
        #expect(comma.value(token, scale: 100) == 123_450)
        #expect(dot.value(token, scale: 100) == nil)
        #expect(comma.value(ReceiptParser.MoneyToken(core: "12.10.26", negative: false), scale: 100) == nil)
        #expect(whole.value(ReceiptParser.MoneyToken(core: "25.000", negative: false), scale: 100) == 2_500_000)
    }

    @Test(arguments: [
        ("Subtotal", ReceiptParser.LineCategory.subtotal), ("SUB TOTAL", .subtotal), ("Grand Total", .total),
        ("Total incl. VAT", .total), ("MwSt gesamt", .tax), ("Service Charge 10%", .service), ("Trinkgeld", .tip),
        ("Rabatt", .discount), ("10% off", .discount), ("VISA ****1234", .payment), ("Rückgeld", .payment),
        ("合計", .total), ("小計", .subtotal), ("税込合計", .total), ("内消費税", .tax), ("합계", .total), ("Tổng cộng", .total),
    ])
    func lineKinds(label: String, category: ReceiptParser.LineCategory) {
        #expect(ReceiptParser.classify(ReceiptParser.normalized(label)) == category)
    }

    @Test(arguments: ["Coffee", "Tipsy cake", "Barbecue platter", "Carte blanche"])
    func itemsAreNotMistakenForKeywords(label: String) {
        #expect(ReceiptParser.classify(ReceiptParser.normalized(label)) == nil)
    }

    @Test func namesLoseAmountsCodesAndVATClasses() {
        #expect(ReceiptParser.cleanName("4011 Bananen 1,68 A") == "Bananen")
        #expect(ReceiptParser.cleanName("2 x Beer 7.00") == "Beer")
        #expect(ReceiptParser.cleanName("Pad Thai ....... 180.00 THB") == "Pad Thai")
        #expect(ReceiptParser.quantity(in: "3 x Espresso 6.00") == 3)
        #expect(ReceiptParser.quantity(in: "Espresso 2 @ 2.00 4.00") == 2)
        #expect(ReceiptParser.quantity(in: "Espresso 2.00") == 1)
        #expect(ReceiptParser.quantityOnly("2 x 1,49") == 2)
        #expect(ReceiptParser.quantityOnly("2 x 1,49  2,98") == nil)
    }

    @Test func currencyFromCodesAndSymbols() {
        #expect(ReceiptParser.detectCurrency(receiptRows("Total  EUR 12.50")) == "EUR")
        #expect(ReceiptParser.detectCurrency(receiptRows("Pho  85.000₫\nTotal  85.000₫")) == "VND")
        #expect(ReceiptParser.detectCurrency(receiptRows("合計  1,200円")) == "JPY")
        #expect(ReceiptParser.detectCurrency(receiptRows("合计  ¥58.00\n人民币  58元")) == "CNY")
        #expect(ReceiptParser.detectCurrency(receiptRows("Total  $12.50")) == nil)
        // A three-letter word that happens to be a code only counts next to an amount.
        #expect(ReceiptParser.detectCurrency(receiptRows("ALL DAY BREAKFAST  9.50")) == nil)
    }

    /// A photo turned slightly: prices on the right sit half a line higher than their names. The text's
    /// own slope straightens it out.
    @Test func tiltedPhotosStillPairNamesWithPrices() {
        let slope = -0.03
        var pieces: [OCRFragment] = []
        for (index, (name, price)) in [("BREAKFAST", "¥2,500"), ("DINNER", "¥4,000"), ("TAXI", "¥1,200")].enumerated() {
            let y = 0.20 + Double(index) * 0.03
            pieces.append(OCRFragment(text: name, box: OCRBox(x: 0.05, y: y, width: 0.4, height: 0.02), slope: slope))
            // Same printed line, but further right, so higher up on a photo tilted this way.
            pieces.append(OCRFragment(text: price, box: OCRBox(x: 0.75, y: y + slope * (0.825 - 0.25), width: 0.15, height: 0.02)))
        }
        #expect(LineGrouper.rows(pieces).map(\.text) == ["BREAKFAST ¥2,500", "DINNER ¥4,000", "TAXI ¥1,200"])
    }

    @Test func rowsAreRebuiltFromPieces() throws {
        let pieces = [
            OCRFragment(text: "4.20", box: OCRBox(x: 0.8, y: 0.150, width: 0.1, height: 0.02)),
            OCRFragment(text: "Coffee", box: OCRBox(x: 0.1, y: 0.100, width: 0.2, height: 0.02)),
            OCRFragment(text: "Cake", box: OCRBox(x: 0.1, y: 0.148, width: 0.2, height: 0.02)),
            OCRFragment(text: "3.50", box: OCRBox(x: 0.8, y: 0.104, width: 0.1, height: 0.02)),
            OCRFragment(text: " ", box: OCRBox(x: 0.5, y: 0.5, width: 0.1, height: 0.02)),
        ]
        let rows = LineGrouper.rows(pieces)
        #expect(rows.map(\.text) == ["Coffee 3.50", "Cake 4.20"])
        let box = try #require(rows.first?.box)
        #expect(abs(box.x - 0.1) < 1e-9 && abs(box.y - 0.1) < 1e-9)
        #expect(abs(box.width - 0.8) < 1e-9 && abs(box.height - 0.024) < 1e-9)
    }
}
