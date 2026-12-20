@testable import Harness
import Testing

struct EncoderLimitSuite {
    @Test
    func onlyLowersRequestsInsideTheSourceWindow() throws {
        let limit = try #require(EncoderLimit("339,405,2000"))
        #expect(limit.apply(8000, frame: 338) == 8000)
        #expect(limit.apply(8000, frame: 339) == 2000)
        #expect(limit.apply(1500, frame: 365) == 1500)
        #expect(limit.apply(8000, frame: 404) == 2000)
        #expect(limit.apply(8000, frame: 405) == 8000)
        #expect(EncoderLimit("405,339,2000") == nil)
    }
}
