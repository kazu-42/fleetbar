import FleetBarCore
import Foundation
import Testing

@Suite struct HostListTests {
    private let vm = HostEntry(name: "Build VM", ssh: "build-vm")

    @Test func addingAppendsANewHost() throws {
        let hosts = try HostList.adding(vm, to: HostList.defaultHosts)
        #expect(hosts == [.thisMac, vm])
    }

    @Test func addingAnExistingNameUpdatesItInPlace() throws {
        let hosts = try HostList.adding(HostEntry(name: "Build VM", ssh: "build-vm-2"), to: [.thisMac, vm])
        #expect(hosts == [.thisMac, HostEntry(name: "Build VM", ssh: "build-vm-2")])
    }

    @Test func removingDropsTheHost() throws {
        #expect(try HostList.removing(named: "Build VM", from: [.thisMac, vm]) == [.thisMac])
        #expect(try HostList.removing(named: "This Mac", from: [.thisMac, vm]) == [vm])
    }

    @Test func removingAnUnknownNameFails() {
        #expect(throws: HostListError.notFound("Nope")) {
            try HostList.removing(named: "Nope", from: [.thisMac])
        }
    }

    @Test func theCommandLineAssignmentSplitsAtTheFirstEquals() throws {
        #expect(try HostList.parseAssignment("Build VM=build-vm") == vm)
        #expect(try HostList.parseAssignment(" Office Mac = office ") == HostEntry(name: "Office Mac", ssh: "office"))
        #expect(try HostList.parseAssignment("me=user@host.example") == HostEntry(name: "me", ssh: "user@host.example"))
    }

    @Test(arguments: ["no-equals", "=alias", " =alias", "name=", "name=-oProxyCommand=evil", "name=two words", "name=tab\there"])
    func badAssignmentsAreRejected(text: String) {
        #expect(throws: HostListError.self) {
            try HostList.parseAssignment(text)
        }
    }

    @Test func decodeReadsLocalAndSSHHosts() throws {
        let json = #"[{"name": "This Mac"}, {"name": "Build VM", "ssh": "build-vm"}]"#
        #expect(try HostList.decode(Data(json.utf8)) == [.thisMac, vm])
    }

    @Test func decodeRejectsDuplicateNames() {
        let json = #"[{"name": "A"}, {"name": "A", "ssh": "a"}]"#
        #expect(throws: HostListError.duplicateName("A")) {
            try HostList.decode(Data(json.utf8))
        }
    }

    @Test func decodeRejectsAnAliasThatCouldBeAnOption() {
        let json = #"[{"name": "A", "ssh": "-oProxyCommand=evil"}]"#
        #expect(throws: HostListError.invalidAlias("-oProxyCommand=evil")) {
            try HostList.decode(Data(json.utf8))
        }
    }

    @Test func decodeRejectsMalformedJSON() {
        #expect(throws: (any Error).self) {
            try HostList.decode(Data(#"{"name": "not an array"}"#.utf8))
        }
    }

    @Test func encodingLeavesOutTheAliasOfThisMac() throws {
        let text = String(decoding: try HostList.encode([.thisMac, vm]), as: UTF8.self)
        let objects = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: String]])
        #expect(objects == [["name": "This Mac"], ["name": "Build VM", "ssh": "build-vm"]])
    }

    @Test func unusedNamesGetANumber() {
        #expect(HostList.unusedName("build-vm", in: [.thisMac]) == "build-vm")
        #expect(HostList.unusedName("This Mac", in: [.thisMac]) == "This Mac 2")
        #expect(HostList.unusedName("a", in: [HostEntry(name: "a"), HostEntry(name: "a 2")]) == "a 3")
    }
}

@Suite struct HostStoreTests {
    private func temporaryStore() -> (HostStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "FleetBarTests-\(UUID().uuidString)")
        return (HostStore(url: directory.appending(path: "nested/hosts.json")), directory)
    }

    @Test func aMissingFileMeansJustThisMac() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(try store.load() == [.thisMac])
        #expect(!FileManager.default.fileExists(atPath: store.url.path))
    }

    @Test func savedHostsLoadBack() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let hosts = [HostEntry.thisMac, HostEntry(name: "Build VM", ssh: "build-vm")]
        try store.save(hosts)
        #expect(try store.load() == hosts)
        try store.save(HostList.removing(named: "This Mac", from: store.load()))
        #expect(try store.load() == [HostEntry(name: "Build VM", ssh: "build-vm")])
    }

    @Test func createIfMissingWritesTheDefaultOnce() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try store.createIfMissing()
        #expect(try store.load() == [.thisMac])
        try store.save([HostEntry(name: "Only", ssh: "only")])
        try store.createIfMissing()
        #expect(try store.load() == [HostEntry(name: "Only", ssh: "only")])
    }

    @Test func aBrokenFileIsAnErrorNotTheDefault() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data("[{\"name\": ".utf8).write(to: store.url)
        #expect(throws: (any Error).self) {
            try store.load()
        }
    }
}
