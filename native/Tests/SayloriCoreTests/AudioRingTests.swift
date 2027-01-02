import XCTest
import AudioRing
import CoreAudio

final class AudioRingTests:XCTestCase {
    func testProcessedVoiceChannelNeverMixesAuxiliaryChannels() throws {
        let ring=try XCTUnwrap(say_ring_create_channel(4,3,1,0));defer{say_ring_destroy(ring)}
        var samples:[Float]=[0.1,0.9,0.8,-0.2,0.9,0.8]
        samples.withUnsafeMutableBytes{bytes in
            var buffer=AudioBufferList(mNumberBuffers:1,mBuffers:AudioBuffer(mNumberChannels:3,mDataByteSize:UInt32(bytes.count),mData:bytes.baseAddress))
            say_ring_write_frames(ring,&buffer,2)
        }
        var output=[Float](repeating:0,count:4)
        XCTAssertEqual(say_ring_read(ring,&output,4),2)
        XCTAssertEqual(Array(output.prefix(2)),[0.1,-0.2])
    }
    func testTapUsesActualFrameLengthNotBufferCapacity() throws {
        let ring=try XCTUnwrap(say_ring_create(4,1,0));defer{say_ring_destroy(ring)}
        var samples:[Float]=[0.25,0.5,99,99,99,99,99,99]
        samples.withUnsafeMutableBytes{bytes in
            var buffer=AudioBufferList(mNumberBuffers:1,mBuffers:AudioBuffer(mNumberChannels:1,mDataByteSize:UInt32(bytes.count),mData:bytes.baseAddress))
            say_ring_write_frames(ring,&buffer,2)
        }
        var output=[Float](repeating:0,count:4)
        XCTAssertEqual(say_ring_read(ring,&output,4),2)
        XCTAssertEqual(Array(output.prefix(2)),[0.25,0.5])
        XCTAssertEqual(say_ring_overflow(ring),0)
    }
    func testRingMixesAndDetectsOverflow() throws {
        let ring=try XCTUnwrap(say_ring_create(4,2,1));defer{say_ring_destroy(ring)}
        var samples:[Float]=[0.4,0.2,-0.4,-0.2,1,1]
        samples.withUnsafeMutableBytes{bytes in
            var buffer=AudioBufferList(mNumberBuffers:1,mBuffers:AudioBuffer(mNumberChannels:2,mDataByteSize:UInt32(bytes.count),mData:bytes.baseAddress))
            say_ring_write_frames(ring,&buffer,Int.max)
        }
        var result=[Float](repeating:0,count:4)
        XCTAssertEqual(say_ring_read(ring,&result,2),2)
        XCTAssertEqual(result[0],0.3,accuracy:0.0001);XCTAssertEqual(result[1],-0.3,accuracy:0.0001)
        XCTAssertEqual(say_ring_read(ring,&result,4),1);XCTAssertEqual(result[0],1)
        for _ in 0..<2{samples.withUnsafeMutableBytes{bytes in
            var buffer=AudioBufferList(mNumberBuffers:1,mBuffers:AudioBuffer(mNumberChannels:2,mDataByteSize:UInt32(bytes.count),mData:bytes.baseAddress))
            say_ring_write_frames(ring,&buffer,Int.max)
        }}
        XCTAssertEqual(say_ring_overflow(ring),1)
        say_ring_discard(ring)
        XCTAssertEqual(say_ring_overflow(ring),0)
        XCTAssertEqual(say_ring_read(ring,&result,4),0)
    }
}
