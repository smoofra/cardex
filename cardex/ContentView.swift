//
//  ContentView.swift
//  cardex
//
//  Created by Lawrence D'Anna on 5/12/26.
//

import SwiftUI

struct ContentView: View {
    @StateObject private var rfidService = RFIDReaderService()
    @State private var showingScanner = false
    @State private var title: String? = nil
    @State private var isFetchingTitle = false
    @State private var scannedID: Identifier? = nil
    @State private var scannedEPC: String? = nil
    @State private var saveError: String? = nil
    @State private var showingDOIEditor = false
    @State private var doiEditText = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Image(systemName: "book")
                    .imageScale(.large)
                    .foregroundStyle(.tint)
                Text("Scan an ISBN, LCCN or DOI")
                    .font(.title2)

                if scannedID != nil || scannedEPC != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        if let scannedID {
                            HStack {
                                Text(scannedID.description)
                                if case .doi(let value) = scannedID {
                                    Button {
                                        doiEditText = value
                                        showingDOIEditor = true
                                    } label: {
                                        Image(systemName: "pencil")
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                            if isFetchingTitle {
                                ProgressView()
                                    .scaleEffect(0.7)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else if let title = title {
                                Text(title)
                                    .font(.body)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if let epc = scannedEPC {
                            Text("RFID: \(epc)")
                        }
                    }
                    .font(.body)
                    .monospaced()
                    .padding(.top, 8)
                }

                Button {
                    showingScanner = true
                } label: {
                    Label("Scan ISBN, LCCN or DOI", systemImage: "barcode.viewfinder")
                        .font(.headline)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(.tint, in: Capsule())
                        .foregroundStyle(.white)
                }
                .padding(.top, 12)

                NavigationLink(destination: RFIDInventoryView(onConfirm: { epc in
                    scannedEPC = epc
                }, service: rfidService)) {
                    Label("Scan RFID", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.headline)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 12)
                        .background(.tint, in: Capsule())
                        .foregroundStyle(.white)
                }

                if let id = scannedID, let epc = scannedEPC {
                    Button {
                        rfidService.clearTags()
                        save(identifier: id, epc: epc, title: title ?? "")
                    } label: {
                        Label("Save", systemImage: "square.and.arrow.down")
                            .font(.headline)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                            .background(.green, in: Capsule())
                            .foregroundStyle(.white)
                    }
                }

                if let error = saveError {
                    Text(error)
                        .foregroundStyle(.red)
                        .font(.caption)
                }
            }
            .padding()
            .navigationTitle("cardex")
            .alert("Edit DOI", isPresented: $showingDOIEditor) {
                TextField("DOI", text: $doiEditText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    let trimmed = doiEditText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    scannedID = .doi(trimmed)
                    title = nil
                    isFetchingTitle = true
                    Task {
                        title = await lookupDOITitle(doi: trimmed)
                        isFetchingTitle = false
                    }
                }
            }
            .sheet(isPresented: $showingScanner) {
                NavigationStack {
                    ISBNScannerView { identifier in
                        scannedID = identifier
                        title = nil
                        isFetchingTitle = true
                        switch identifier {
                        case .isbn(let isbn):
                            Task {
                                title = await lookupISBNTitle(isbn: isbn)
                                isFetchingTitle = false
                            }
                        case .doi(let doi):
                            Task {
                                title = await lookupDOITitle(doi: doi)
                                isFetchingTitle = false
                            }
                        case .lccn(let lccn):
                            Task {
                                title = await lookupLCCNTitle(lccn: lccn)
                                isFetchingTitle = false
                            }
                        }
                    }
                }
            }
        }
    }

    private func lookupISBNTitle(isbn: String) async -> String? {
        guard let url = URL(string: "https://openlibrary.org/isbn/\(isbn).json") else { return nil }
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        struct Book: Decodable { let title: String }
        return (try? JSONDecoder().decode(Book.self, from: data))?.title
    }

    private func lookupLCCNTitle(lccn: String) async -> String? {
        guard let encoded = lccn.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://openlibrary.org/search.json?lccn=\(encoded)&limit=1")
        else { return nil }
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        struct Response: Decodable {
            struct Doc: Decodable { let title: String? }
            let docs: [Doc]
        }
        return (try? JSONDecoder().decode(Response.self, from: data))?.docs.first?.title
    }

    private func lookupDOITitle(doi: String) async -> String? {
        let prefix = doi.components(separatedBy: "/").first ?? ""
        guard let raURL = URL(string: "https://doi.org/ra/\(prefix)"),
              let (raData, _) = try? await URLSession.shared.data(from: raURL),
              let raArray = try? JSONDecoder().decode([[String: String]].self, from: raData),
              let ra = raArray.first?["RA"]
        else { return nil }

        switch ra {
        case "Crossref":
            return await lookupCrossrefTitle(doi: doi)
        case "DataCite":
            return await lookupDataCiteTitle(doi: doi)
        default:
            return nil
        }
    }

    private func lookupCrossrefTitle(doi: String) async -> String? {
        let encoded = doi.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? doi
        guard let url = URL(string: "https://api.crossref.org/works/\(encoded)") else { return nil }
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        struct Response: Decodable {
            struct Message: Decodable { let title: [String] }
            let message: Message
        }
        return (try? JSONDecoder().decode(Response.self, from: data))?.message.title.first
    }

    private func lookupDataCiteTitle(doi: String) async -> String? {
        let encoded = doi.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? doi
        guard let url = URL(string: "https://api.datacite.org/dois/\(encoded)") else { return nil }
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        struct Response: Decodable {
            struct Data: Decodable {
                struct Attributes: Decodable {
                    struct Title: Decodable { let title: String }
                    let titles: [Title]
                }
                let attributes: Attributes
            }
            let data: Data
        }
        return (try? JSONDecoder().decode(Response.self, from: data))?.data.attributes.titles.first?.title
    }

    private func csvField(_ s: String) -> String {
        let specials: Set<Unicode.Scalar> = [",", "\"", "\n", "\r"]
        if s.unicodeScalars.contains(where: { specials.contains($0) }) {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }

    private func save(identifier: Identifier, epc: String, title: String) {
        var isbn: String = ""
        var doi: String = ""
        var lccn: String = ""
        switch identifier {
        case .isbn(let x):
            isbn = x
        case .doi(let x):
            doi = x
        case .lccn(let x):
            lccn = x
        }
        let fileName = "cardex.csv"

        let dir: URL
        if let icloud = FileManager.default.url(forUbiquityContainerIdentifier: nil) {
            dir = icloud.appendingPathComponent("Documents", isDirectory: true)
        } else {
            dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        }

        let fileURL = dir.appendingPathComponent(fileName)
        let line = "\(csvField(isbn)),\(csvField(doi)),\(csvField(lccn)),\(csvField(epc)),\(csvField(title))\r\n"
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let handle = try FileHandle(forWritingTo: fileURL)
                try handle.seekToEnd()
                handle.write(Data(line.utf8))
                try handle.close()
            } else {
                let header = "isbn,doi,lccn,epc,title\r\n"
                try (header + line).write(to: fileURL, atomically: true, encoding: .utf8)
            }
            scannedID = nil
            self.title = nil
            scannedEPC = nil
            saveError = nil
        } catch {
            saveError = "Save failed: \(error.localizedDescription)"
        }
    }
}

#Preview {
    ContentView()
}
