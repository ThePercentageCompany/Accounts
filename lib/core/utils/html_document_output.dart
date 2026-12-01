import 'dart:convert';

import 'html_document_output_io.dart'
    if (dart.library.js_interop) 'html_document_output_web.dart';

/// How a rendered HTML document design was handed to the user.
enum HtmlDocumentOutput {
  /// The browser print dialog opened (Print, or "Save as PDF" to download).
  printDialog,

  /// The document opened in the system browser, ready to print or save.
  openedInBrowser,
}

/// Whether this platform can print or save an HTML document design as-is.
bool get htmlDocumentOutputSupported => htmlDocumentOutputSupportedPlatform;

/// Opens [html] so the user can print it or save it as a PDF, keeping the
/// company HTML design exactly. [title] becomes the suggested PDF file name.
Future<HtmlDocumentOutput> openHtmlDocument(
  String html, {
  required String title,
}) =>
    openHtmlDocumentPlatform(withDocumentTitle(html, title), title);

/// Browsers suggest the document title as the "Save as PDF" file name.
String withDocumentTitle(String html, String title) {
  final tag = '<title>${const HtmlEscape().convert(title)}</title>';
  final existing = RegExp(r'<title>[\s\S]*?</title>', caseSensitive: false);
  if (existing.hasMatch(html)) return html.replaceFirst(existing, tag);
  final head = RegExp(r'<head[^>]*>', caseSensitive: false).firstMatch(html);
  if (head != null) return html.replaceRange(head.end, head.end, tag);
  return '<head>$tag</head>$html';
}
