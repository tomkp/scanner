import Foundation
import Testing
@testable import Scanner

private let flatbedOnly = """
<?xml version="1.0" encoding="UTF-8"?>
<scan:ScannerCapabilities xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm">
  <pwg:Version>2.62</pwg:Version>
  <pwg:MakeAndModel>Example All-in-One</pwg:MakeAndModel>
  <scan:Platen>
    <scan:PlatenInputCaps>
      <scan:MinWidth>8</scan:MinWidth>
      <scan:MaxWidth>2550</scan:MaxWidth>
      <scan:MinHeight>8</scan:MinHeight>
      <scan:MaxHeight>3508</scan:MaxHeight>
      <scan:SettingProfiles>
        <scan:SettingProfile>
          <scan:ColorModes>
            <scan:ColorMode>BlackAndWhite1</scan:ColorMode>
            <scan:ColorMode>Grayscale8</scan:ColorMode>
            <scan:ColorMode>RGB24</scan:ColorMode>
          </scan:ColorModes>
          <scan:DocumentFormats>
            <pwg:DocumentFormat>image/jpeg</pwg:DocumentFormat>
            <pwg:DocumentFormat>application/pdf</pwg:DocumentFormat>
            <scan:DocumentFormatExt>image/jpeg</scan:DocumentFormatExt>
          </scan:DocumentFormats>
          <scan:SupportedResolutions>
            <scan:DiscreteResolutions>
              <scan:DiscreteResolution><scan:XResolution>75</scan:XResolution><scan:YResolution>75</scan:YResolution></scan:DiscreteResolution>
              <scan:DiscreteResolution><scan:XResolution>300</scan:XResolution><scan:YResolution>300</scan:YResolution></scan:DiscreteResolution>
              <scan:DiscreteResolution><scan:XResolution>600</scan:XResolution><scan:YResolution>600</scan:YResolution></scan:DiscreteResolution>
            </scan:DiscreteResolutions>
          </scan:SupportedResolutions>
        </scan:SettingProfile>
      </scan:SettingProfiles>
      <scan:MaxOpticalXResolution>1200</scan:MaxOpticalXResolution>
    </scan:PlatenInputCaps>
  </scan:Platen>
  <scan:BrightnessSupport><scan:Min>0</scan:Min><scan:Max>2000</scan:Max></scan:BrightnessSupport>
</scan:ScannerCapabilities>
"""

private let withFeeder = """
<?xml version="1.0" encoding="UTF-8"?>
<scan:ScannerCapabilities xmlns:scan="http://schemas.hp.com/imaging/escl/2011/05/03" xmlns:pwg="http://www.pwg.org/schemas/2010/12/sm">
  <pwg:Version>2.1</pwg:Version>
  <scan:Platen>
    <scan:PlatenInputCaps>
      <scan:MaxWidth>2550</scan:MaxWidth>
      <scan:MaxHeight>3508</scan:MaxHeight>
    </scan:PlatenInputCaps>
  </scan:Platen>
  <scan:Adf>
    <scan:AdfSimplexInputCaps>
      <scan:MaxWidth>2550</scan:MaxWidth>
      <scan:MaxHeight>4200</scan:MaxHeight>
      <scan:SettingProfiles>
        <scan:SettingProfile>
          <scan:ColorModes><scan:ColorMode>Grayscale8</scan:ColorMode></scan:ColorModes>
          <scan:SupportedResolutions>
            <scan:XResolutionRange><scan:Min>100</scan:Min><scan:Max>400</scan:Max><scan:Step>1</scan:Step></scan:XResolutionRange>
            <scan:YResolutionRange><scan:Min>100</scan:Min><scan:Max>400</scan:Max><scan:Step>1</scan:Step></scan:YResolutionRange>
          </scan:SupportedResolutions>
        </scan:SettingProfile>
      </scan:SettingProfiles>
    </scan:AdfSimplexInputCaps>
    <scan:AdfOptions>
      <scan:AdfOption>DetectPaperLoaded</scan:AdfOption>
      <scan:AdfOption>Duplex</scan:AdfOption>
    </scan:AdfOptions>
  </scan:Adf>
</scan:ScannerCapabilities>
"""

@Suite struct CapabilitiesTests {
    @Test func readsAFlatbed() throws {
        let capabilities = try #require(ScannerCapabilities(xml: Data(flatbedOnly.utf8)))
        #expect(capabilities.version == "2.62")
        #expect(capabilities.makeAndModel == "Example All-in-One")
        #expect(capabilities.sources == [.flatbed])
        let platen = try #require(capabilities.platen)
        #expect(platen.limit == ScanRegion(width: 2550, height: 3508))
        #expect(platen.resolutions == [75, 300, 600])
        #expect(platen.colourModes == ["BlackAndWhite1", "Grayscale8", "RGB24"])
        #expect(platen.formats == ["image/jpeg", "application/pdf"])
        #expect(capabilities.feeder == nil)
    }

    @Test func readsAFeederWithResolutionRangeAndDuplexOption() throws {
        let capabilities = try #require(ScannerCapabilities(xml: Data(withFeeder.utf8)))
        #expect(capabilities.version == "2.1")
        #expect(capabilities.sources == [.flatbed, .feeder, .feederDuplex])
        let feeder = try #require(capabilities.feeder)
        #expect(feeder.limit == ScanRegion(width: 2550, height: 4200))
        #expect(feeder.resolutions == [100, 150, 200, 300, 400])
        #expect(feeder.colourModes == ["Grayscale8"])
        #expect(capabilities.source(.feederDuplex) == feeder)
    }

    @Test func rejectsOtherDocuments() {
        #expect(ScannerCapabilities(xml: Data("<html><body>404</body></html>".utf8)) == nil)
        #expect(ScannerCapabilities(xml: Data("not xml".utf8)) == nil)
    }
}

@Suite struct SettingsTests {
    @Test func flatbedRequest() {
        let xml = ScanSettings(colour: .colour, dpi: 300, region: ScanRegion(width: 2480, height: 3508)).xml
        #expect(xml.contains("<pwg:InputSource>Platen</pwg:InputSource>"))
        #expect(xml.contains("<scan:ColorMode>RGB24</scan:ColorMode>"))
        #expect(xml.contains("<scan:XResolution>300</scan:XResolution>"))
        #expect(xml.contains("<pwg:Width>2480</pwg:Width>"))
        #expect(xml.contains("<pwg:Height>3508</pwg:Height>"))
        #expect(xml.contains("<pwg:Version>2.62</pwg:Version>"))
        #expect(!xml.contains("Duplex"))
        #expect(XMLParser(data: Data(xml.utf8)).parse())
    }

    @Test func duplexFeederRequest() {
        let xml = ScanSettings(colour: .greyscale, dpi: 150, source: .feederDuplex,
                               region: ScanRegion(width: 2550, height: 4200), version: "2.1").xml
        #expect(xml.contains("<pwg:InputSource>Feeder</pwg:InputSource>"))
        #expect(xml.contains("<scan:Duplex>true</scan:Duplex>"))
        #expect(xml.contains("<scan:ColorMode>Grayscale8</scan:ColorMode>"))
        #expect(xml.contains("<pwg:Version>2.1</pwg:Version>"))
        #expect(XMLParser(data: Data(xml.utf8)).parse())
    }

    @Test func paperIsKeptWithinTheScanner() {
        let small = ScanRegion(width: 2400, height: 3400)
        #expect(PaperSize.a4.region(within: nil) == ScanRegion(width: 2480, height: 3508))
        #expect(PaperSize.a4.region(within: small) == small)
        #expect(PaperSize.letter.region(within: ScanRegion(width: 2550, height: 3508)) == ScanRegion(width: 2550, height: 3300))
        #expect(PaperSize.wholeGlass.region(within: small) == small)
        #expect(PaperSize.wholeGlass.region(within: nil) == ScanRegion(width: 2550, height: 3508))
    }

    @Test func legalNeedsALongEnoughScanner() {
        #expect(!PaperSize.legal.fits(nil))
        #expect(!PaperSize.legal.fits(ScanRegion(width: 2550, height: 3508)))
        #expect(PaperSize.legal.fits(ScanRegion(width: 2550, height: 4200)))
        #expect(PaperSize.a4.fits(nil))
    }

    @Test func resolutionChoices() {
        #expect(ScanModel.resolutionChoices(supported: nil) == [150, 300, 600])
        #expect(ScanModel.resolutionChoices(supported: [75, 100, 150, 200, 300, 400, 600, 1200]) == [150, 300, 600])
        #expect(ScanModel.resolutionChoices(supported: [300, 100]) == [300])
        #expect(ScanModel.resolutionChoices(supported: [400, 200]) == [200, 400])
    }
}

@Suite struct AddressTests {
    @Test func jobURLKeepsTheAddressThatWorked() {
        let base = URL(string: "https://scanner.local:443/eSCL")!
        #expect(ESCLClient.jobURL(location: "http://192.168.1.9:8080/eSCL/ScanJobs/abc", baseURL: base)?.absoluteString
                == "https://scanner.local:443/eSCL/ScanJobs/abc")
        #expect(ESCLClient.jobURL(location: "/eSCL/ScanJobs/abc", baseURL: base)?.absoluteString
                == "https://scanner.local:443/eSCL/ScanJobs/abc")
    }

    @Test func discoveryURL() {
        #expect(ScannerDiscovery.url(host: "scanner.local.", port: 8080, path: nil, secure: false)?.absoluteString
                == "http://scanner.local:8080/eSCL")
        #expect(ScannerDiscovery.url(host: "scanner.local.", port: 443, path: "/eSCL/", secure: true)?.absoluteString
                == "https://scanner.local:443/eSCL")
        #expect(ScannerDiscovery.url(host: "scanner.local", port: 80, path: "scan/escl", secure: false)?.absoluteString
                == "http://scanner.local:80/scan/escl")
        #expect(ScannerDiscovery.url(host: "", port: 80, path: nil, secure: false) == nil)
        #expect(ScannerDiscovery.url(host: "scanner.local", port: 0, path: nil, secure: false) == nil)
    }

    @Test func scannerInfo() {
        let info = ScannerInfo(name: "Example 7100 series [ABCDEF] (1234)", url: URL(string: "https://scanner.local/eSCL")!)
        #expect(info.displayName == "Example 7100 series")
        #expect(info.secureURL != nil)
        #expect(info.plainURL == nil)
        var both = info
        both.plainURL = URL(string: "http://scanner.local:8080/eSCL")
        #expect(both.candidates.map(\.scheme) == ["https", "http"])
    }
}
