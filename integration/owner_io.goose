import std;
import os;
import dd_encoding;
import linux.completion;
import linux.poll;

fn receive(fd: i64) -> Encoded {
    loop {
        assert(completion::descriptor() == fd);
        let done,ok = poll_encoding();
        if ok { return done; }
        assert(linux::wait_one(fd,linux::READ,5000) == linux::READ);
    }
}
