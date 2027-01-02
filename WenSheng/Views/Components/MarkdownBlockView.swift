import SwiftUI
import UIKit

/// 增强版轻量 Markdown 文档渲染视图：
/// 支持多级标题、合并引用块、有序/无序多级列表、任务清单、分隔线、代码块（带一键复制）与表格。
struct MarkdownBlockView: View {
    let source: String

    private enum Block {
        case heading(level: Int, text: String)
        case quote(String)
        case bullet(level: Int, text: String)
        case ordered(index: String, text: String)
        case task(checked: Bool, text: String)
        case divider
        case code(language: String, code: String)
        case table(headers: [String], rows: [[String]])
        case paragraph(String)
    }

    private var blocks: [Block] {
        var result: [Block] = []
        var paragraphLines: [String] = []
        var quoteLines: [String] = []
        var codeLines: [String] = []
        var codeLang = ""
        var inCodeFence = false

        let rawLines = source.components(separatedBy: .newlines)

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            result.append(.paragraph(paragraphLines.joined(separator: "\n")))
            paragraphLines.removeAll(keepingCapacity: true)
        }

        func flushQuote() {
            guard !quoteLines.isEmpty else { return }
            result.append(.quote(quoteLines.joined(separator: "\n")))
            quoteLines.removeAll(keepingCapacity: true)
        }

        var idx = 0
        while idx < rawLines.count {
            let rawLine = rawLines[idx]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if inCodeFence {
                if trimmed.hasPrefix("```") {
                    result.append(.code(language: codeLang, code: codeLines.joined(separator: "\n")))
                    codeLines.removeAll(keepingCapacity: true)
                    codeLang = ""
                    inCodeFence = false
                } else {
                    codeLines.append(rawLine)
                }
                idx += 1
                continue
            }

            if trimmed.hasPrefix("```") {
                flushParagraph()
                flushQuote()
                codeLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                inCodeFence = true
                idx += 1
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                flushQuote()
                idx += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                let body = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                quoteLines.append(body)
                idx += 1
                continue
            } else {
                flushQuote()
            }

            // Markdown 表格检测（当前行含 | 且下一行为分隔符 |---|）
            if trimmed.contains("|"), idx + 1 < rawLines.count {
                let nextTrimmed = rawLines[idx + 1].trimmingCharacters(in: .whitespaces)
                if Self.isTableSeparator(nextTrimmed) {
                    flushParagraph()
                    let headers = Self.parseTableRow(trimmed)
                    var tableRows: [[String]] = []
                    idx += 2
                    while idx < rawLines.count {
                        let rowTrimmed = rawLines[idx].trimmingCharacters(in: .whitespaces)
                        guard rowTrimmed.contains("|"), !rowTrimmed.isEmpty else { break }
                        tableRows.append(Self.parseTableRow(rowTrimmed, targetCount: headers.count))
                        idx += 1
                    }
                    result.append(.table(headers: headers, rows: tableRows))
                    continue
                }
            }

            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushParagraph()
                result.append(.divider)
                idx += 1
                continue
            }

            if trimmed.hasPrefix("### ") {
                flushParagraph()
                result.append(.heading(level: 3, text: String(trimmed.dropFirst(4))))
            } else if trimmed.hasPrefix("## ") {
                flushParagraph()
                result.append(.heading(level: 2, text: String(trimmed.dropFirst(3))))
            } else if trimmed.hasPrefix("# ") {
                flushParagraph()
                result.append(.heading(level: 1, text: String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("- [ ] ") || trimmed.hasPrefix("* [ ] ") {
                flushParagraph()
                result.append(.task(checked: false, text: String(trimmed.dropFirst(6))))
            } else if trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ")
                        || trimmed.hasPrefix("* [x] ") || trimmed.hasPrefix("* [X] ") {
                flushParagraph()
                result.append(.task(checked: true, text: String(trimmed.dropFirst(6))))
            } else if let ordered = Self.parseOrderedListItem(trimmed) {
                flushParagraph()
                result.append(.ordered(index: ordered.index, text: ordered.text))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                flushParagraph()
                let leadingSpaces = rawLine.prefix { $0 == " " }.count
                let indentLevel = min(leadingSpaces / 2, 2)
                result.append(.bullet(level: indentLevel, text: String(trimmed.dropFirst(2))))
            } else {
                paragraphLines.append(rawLine)
            }
            idx += 1
        }

        if inCodeFence && !codeLines.isEmpty {
            result.append(.code(language: codeLang, code: codeLines.joined(separator: "\n")))
        }
        flushQuote()
        flushParagraph()
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let text):
                    VStack(alignment: .leading, spacing: 4) {
                        Text.markdown(text)
                            .font(level == 1 ? .title3.bold() : (level == 2 ? .headline : .subheadline.weight(.semibold)))
                            .foregroundStyle(.primary)
                        if level <= 2 {
                            Rectangle()
                                .fill(AppTheme.borderSubtle)
                                .frame(height: 0.8)
                        }
                    }
                    .padding(.top, level == 1 ? 4 : 6)

                case .quote(let text):
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(AppTheme.accent)
                            .frame(width: 3)
                        Text.markdown(text)
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .lineSpacing(3)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppTheme.accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                case .bullet(let level, let text):
                    HStack(alignment: .top, spacing: 7) {
                        Circle()
                            .fill(level == 0 ? AppTheme.accent : Color.secondary)
                            .frame(width: level == 0 ? 5 : 4, height: level == 0 ? 5 : 4)
                            .padding(.top, 7)
                        Text.markdown(text)
                            .font(.body)
                            .lineSpacing(3)
                    }
                    .padding(.leading, CGFloat(level) * 14)

                case .ordered(let index, let text):
                    HStack(alignment: .top, spacing: 8) {
                        Text(index)
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(AppTheme.accent)
                            .frame(minWidth: 20, alignment: .trailing)
                            .padding(.top, 3)
                        Text.markdown(text)
                            .font(.body)
                            .lineSpacing(3)
                    }

                case .task(let checked, let text):
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                            .font(.subheadline)
                            .foregroundStyle(checked ? AppTheme.accent : Color.secondary)
                            .padding(.top, 2)
                        Text.markdown(text)
                            .font(.body)
                            .strikethrough(checked)
                            .foregroundStyle(checked ? .secondary : .primary)
                            .lineSpacing(3)
                    }

                case .divider:
                    Divider()
                        .padding(.vertical, 2)

                case .code(let language, let code):
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(language.isEmpty ? "代码 / 原文" : language.uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                UIPasteboard.general.string = code
                            } label: {
                                Label("复制", systemImage: "doc.on.doc")
                                    .font(.caption2)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(AppTheme.accent)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            Text(code)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.primary)
                        }
                    }
                    .padding(10)
                    .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                case .table(let headers, let rows):
                    ScrollView(.horizontal, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 0) {
                                ForEach(Array(headers.enumerated()), id: \.offset) { _, h in
                                    Text.markdown(h)
                                        .font(.caption.weight(.semibold))
                                        .frame(minWidth: 96, maxWidth: 180, alignment: .leading)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                }
                            }
                            .background(AppTheme.ink.opacity(0.06))

                            ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                                Divider()
                                HStack(spacing: 0) {
                                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                        Text.markdown(cell)
                                            .font(.caption)
                                            .frame(minWidth: 96, maxWidth: 180, alignment: .leading)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 7)
                                    }
                                }
                                .background(rIdx % 2 == 1 ? Color.primary.opacity(0.02) : Color.clear)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(AppTheme.borderSubtle, lineWidth: 0.8)
                        )
                    }

                case .paragraph(let text):
                    Text.markdown(text)
                        .font(.body)
                        .lineSpacing(3)
                }
            }
        }
        .textSelection(.enabled)
    }

    private static func parseOrderedListItem(_ trimmed: String) -> (index: String, text: String)? {
        guard let dotRange = trimmed.range(of: #"^\d+\.\s+"#, options: .regularExpression) else {
            return nil
        }
        let prefix = String(trimmed[..<dotRange.upperBound]).trimmingCharacters(in: .whitespaces)
        let body = String(trimmed[dotRange.upperBound...])
        return (prefix, body)
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        guard line.contains("|"), line.contains("-") else { return false }
        let stripped = line.replacingOccurrences(of: "|", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ":", with: "")
            .trimmingCharacters(in: .whitespaces)
        return stripped.isEmpty
    }

    private static func parseTableRow(_ line: String, targetCount: Int? = nil) -> [String] {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        var cells = trimmed.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        if let targetCount {
            while cells.count < targetCount { cells.append("") }
            if cells.count > targetCount { cells = Array(cells.prefix(targetCount)) }
        }
        return cells
    }
}
