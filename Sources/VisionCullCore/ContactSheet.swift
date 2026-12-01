import Foundation

extension PhotoSelection {
    public func writeContactSheet(to url: URL) throws {
        #if os(macOS)
        guard url.pathExtension.lowercased() == "html", !photos.isEmpty else {
            throw WorkflowError.message("Choose a .html file and at least one ranked photo.")
        }
        var document = """
        <!doctype html>
        <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <title>VisionCull Top Picks</title>
        <style>
          :root {color-scheme: light dark; font: 16px system-ui}
          body {max-width: 90rem; margin: auto; padding: 1.5rem}
          main {display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 16rem), 1fr)); gap: 1rem}
          article {border: 1px solid GrayText; border-radius: .75rem; padding: .75rem; overflow-wrap: anywhere}
          img {display: block; width: 100%; aspect-ratio: 4 / 3; object-fit: contain; border-radius: .4rem; background: #222}
          dialog {width: min(64rem, 90vw); max-height: 90vh; border-radius: .75rem}
          dialog img {max-height: 68vh; aspect-ratio: auto}
          dialog::backdrop {background: #000a}
          button {cursor: pointer}
          article button {width: 100%; padding: 0; border: 0; background: transparent}
          .swatch {display: inline-block; width: .9rem; height: .9rem; border: 1px solid GrayText; border-radius: 50%; margin-right: .25rem}
          .caption {white-space: pre-wrap}
        </style></head>
        <body><h1>VisionCull Top Picks</h1><p>\(photos.count) photos</p><main>
        """
        for (index, photo) in photos.enumerated() {
            try Task.checkCancellation()
            let jpeg = try photo.jpegPreview(pixels: 720).base64EncodedString()
            let name = Self.escape(photo.displayName)
            let score = (photo.analysis.aestheticScore ?? 0).formatted(.number.precision(.fractionLength(2)))
            let labels = photo.metadata.subjects + photo.metadata.topics + photo.metadata.moods + photo.metadata.styles
            let palette = Self.swatches(photo.analysis.appearance?.palette ?? [])
            let foreground = photo.analysis.subjectPalette.map { subject in
                "<p>Foreground \(subject.coverage.formatted(.percent.precision(.fractionLength(0)))) \(Self.swatches(subject.colors))</p>"
            } ?? ""
            document += """
            <article><button type="button" class="preview" aria-label="Open photo \(name)">
              <img loading="lazy" alt="\(name)" src="data:image/jpeg;base64,\(jpeg)"></button>
              <h2>\(index + 1). \(name)</h2><p>Vision score \(score)</p>
              <details><summary>Photo details</summary><p class="caption">\(Self.escape(photo.metadata.description))</p>
              <p>\(Self.escape(labels.joined(separator: ", ")))</p><p>\(Self.escape(photo.metadata.capturedAt))</p>
              <p>Scene palette \(palette)</p>\(foreground)</details>
            </article>
            """
        }
        document += """
        </main><dialog aria-label="Photo preview"><form method="dialog"><button>Close</button></form>
        <p id="photo-title"></p><img alt=""></dialog>
        <script>
          const photos = Array.from(document.querySelectorAll('.preview img'));
          const dialog = document.querySelector('dialog');
          const image = dialog.querySelector('img');
          let index = 0;
          function show(i) {
            index = (i + photos.length) % photos.length;
            image.src = photos[index].src;
            image.alt = photos[index].alt;
            document.getElementById('photo-title').textContent = `${index + 1} / ${photos.length}  ${image.alt}`;
          }
          photos.forEach((photo, i) => photo.parentElement.addEventListener('click', () => { show(i); dialog.showModal(); }));
          dialog.addEventListener('keydown', (event) => {
            if (event.key === 'ArrowLeft') show(index - 1);
            if (event.key === 'ArrowRight') show(index + 1);
          });
        </script></body></html>
        """
        try Data(document.utf8).write(to: url, options: .withoutOverwriting)
        #else
        throw WorkflowError.message("Creating an HTML contact sheet requires ImageIO on macOS.")
        #endif
    }

    private static func escape(_ string: String) -> String {
        string.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func swatches(_ colors: [String]) -> String {
        colors.filter { $0.count == 7 && $0.first == "#" && $0.dropFirst().allSatisfy(\.isHexDigit) }.map {
            "<span class=\"swatch\" aria-label=\"\($0)\" title=\"\($0)\" style=\"background-color:\($0)\"></span>"
        }.joined()
    }
}
