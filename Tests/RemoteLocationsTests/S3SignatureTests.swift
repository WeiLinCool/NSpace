import Foundation
import Testing
@testable import RemoteLocations

@Suite struct S3SignatureTests {
    @Test func awsPublishedGetAndPutObjectVectors() throws {
        // Public AWS S3 SigV4 Authorization header examples, 2013-05-24.
        // The S3 example secret has a slash (not a plus) before bPx.
        let parts = try #require(URLComponents(string: "https://examplebucket.s3.amazonaws.com/test.txt"))
        let settings = try RemoteSettings(kind: .s3, endpoint: #require(parts.url),
                                          username: "AKIAIOSFODNN7EXAMPLE",
                                          password: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
                                          bucket: "examplebucket")
        let request = try S3Signature.request("GET", parts: parts, settings: settings,
                                              headers: ["range": "bytes=0-9"],
                                              date: Date(timeIntervalSince1970: 1369353600))
        #expect(request.value(forHTTPHeaderField: "x-amz-date") == "20130524T000000Z")
        let signature = request.value(forHTTPHeaderField: "Authorization")?.split(separator: "=").last
        #expect(signature == "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")

        var putURL = parts
        putURL.percentEncodedPath = "/test%24file.text"
        let put = try S3Signature.request("PUT", parts: putURL, settings: settings,
            payload: "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072",
            headers: ["date": "Fri, 24 May 2013 00:00:00 GMT", "x-amz-storage-class": "REDUCED_REDUNDANCY"],
            date: Date(timeIntervalSince1970: 1369353600))
        let putSignature = put.value(forHTTPHeaderField: "Authorization")?.split(separator: "=").last
        #expect(putSignature == "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd")
    }

    @Test func signingUsesIdenticalEncodedPathAndQueryBytes() throws {
        let url = try #require(URL(string: "https://objects.invalid:9443/%E5%89%8D%E7%BC%80%20%26%23/"))
        let settings = try RemoteSettings(kind: .s3, endpoint: url, username: "fixture-id",
                                          password: "fixture-secret", token: "opaque+/=",
                                          bucket: "my.bucket", region: "ap-southeast-2")
        let endpoint = try S3Endpoint(settings)
        let request = try endpoint.request("GET", path: RemotePath("子目录/a+b %?#&~.txt"))
        #expect(request.url?.absoluteString ==
            "https://objects.invalid:9443/my.bucket/%E5%89%8D%E7%BC%80%20%26%23/%E5%AD%90%E7%9B%AE%E5%BD%95/a%2Bb%20%25%3F%23%26~.txt")
        #expect(request.value(forHTTPHeaderField: "Host") == "objects.invalid:9443")
        let tokenIncluded = request.value(forHTTPHeaderField: "x-amz-security-token") == settings.token
        let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
        let scoped = auth.contains("/ap-southeast-2/s3/aws4_request") && auth.contains(";x-amz-security-token")
        #expect(tokenIncluded && scoped)
        let list = try endpoint.request("GET", query: ["prefix": "目录/", "delimiter": "/", "continuation-token": "+/= %&"])
        #expect(list.url?.query(percentEncoded: true) ==
            "continuation-token=%2B%2F%3D%20%25%26&delimiter=%2F&prefix=%E7%9B%AE%E5%BD%95%2F")
    }

    @Test func rejectsInvalidSettingsAndTraversal() throws {
        let url = try #require(URL(string: "https://objects.invalid"))
        for bucket in ["", "..", "a/b", "../outside", "a?b", "a%2Fb"] {
            #expect(throws: RemoteError.invalidSettings) {
                try S3Endpoint(RemoteSettings(kind: .s3, endpoint: url, username: "test",
                                              password: "test", bucket: bucket))
            }
        }
        for path in ["../parent", "%2e%2e/escape", "a%252f..", "a\\b", "//outside", "a/\u{0}"] {
            #expect(throws: RemoteError.invalidPath) { try RemotePath(path) }
        }
        for address in ["http://objects.invalid", "https://user@objects.invalid/",
                        "https://objects.invalid/?query", "https://objects.invalid/#fragment"] {
            let endpoint = try #require(URL(string: address))
            #expect(throws: RemoteError.invalidSettings) { try RemoteSettings(kind: .s3, endpoint: endpoint) }
        }
    }

    @Test func malformedOrOutOfScopeListingsAreNotPartialSuccess() throws {
        let directory = try RemotePath("子目录")
        for xml in [
            "<Error><Code>NoSuchKey</Code></Error>",
            "<ListBucketResult><IsTruncated>true</IsTruncated></ListBucketResult>",
            "<!DOCTYPE test [<!ENTITY x 'echo'>]><ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>",
            "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key><x/>a</Key></Contents></ListBucketResult>",
            "<ListBucketResult><IsTruncated>false</IsTruncated>",
        ] {
            #expect(throws: RemoteError.invalidResponse) {
                try S3Listing(Data(xml.utf8), directory: directory, prefix: "base/子目录/")
            }
        }
        for key in ["outside", "base/子目录2/bad", "base/子目录/../bad", "base/子目录/%252e%252e",
                    "base/子目录/bad%2Fchild", "base/子目录/bad%5Cchild", "base/子目录/invalid%"] {
            let xml = """
            <ListBucketResult><IsTruncated>false</IsTruncated><EncodingType>url</EncodingType>
            <Contents><Key>\(key)</Key></Contents></ListBucketResult>
            """
            #expect(throws: RemoteError.invalidResponse) {
                try S3Listing(Data(xml.utf8), directory: directory, prefix: "base/子目录/")
            }
        }
    }
}
