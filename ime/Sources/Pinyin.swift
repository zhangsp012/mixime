import Foundation

/// 判断一串字母能不能完整切成拼音音节（只认完整音节，不认简拼）。给「abc」原样字母候选排位用
enum Pinyin {
    /// 普通话的完整音节（不带声调），ü 写成 v（lv、nve），也认 lue、nue。
    /// 不收 m、n、ng、hm、hng 这类叹词音节：收了的话 nihaom 这种打到一半的也算拼音了
    private static let syllables: Set<String> = {
        let groups = [
            "a ai an ang ao e ei en eng er o ou",
            "ba bai ban bang bao bei ben beng bi bian biao bie bin bing bo bu",
            "pa pai pan pang pao pei pen peng pi pian piao pie pin ping po pou pu",
            "ma mai man mang mao me mei men meng mi mian miao mie min ming miu mo mou mu",
            "fa fan fang fei fen feng fo fou fu",
            "da dai dan dang dao de dei den deng di dia dian diao die ding diu dong dou du duan dui dun duo",
            "ta tai tan tang tao te tei teng ti tian tiao tie ting tong tou tu tuan tui tun tuo",
            "na nai nan nang nao ne nei nen neng ni nian niang niao nie nin ning niu nong nou nu nuan nun nuo nv nve nue",
            "la lai lan lang lao le lei leng li lia lian liang liao lie lin ling liu lo long lou lu luan lun luo lv lve lue",
            "ga gai gan gang gao ge gei gen geng gong gou gu gua guai guan guang gui gun guo",
            "ka kai kan kang kao ke kei ken keng kong kou ku kua kuai kuan kuang kui kun kuo",
            "ha hai han hang hao he hei hen heng hong hou hu hua huai huan huang hui hun huo",
            "ji jia jian jiang jiao jie jin jing jiong jiu ju juan jue jun",
            "qi qia qian qiang qiao qie qin qing qiong qiu qu quan que qun",
            "xi xia xian xiang xiao xie xin xing xiong xiu xu xuan xue xun",
            "zha zhai zhan zhang zhao zhe zhei zhen zheng zhi zhong zhou zhu zhua zhuai zhuan zhuang zhui zhun zhuo",
            "cha chai chan chang chao che chen cheng chi chong chou chu chua chuai chuan chuang chui chun chuo",
            "sha shai shan shang shao she shei shen sheng shi shou shu shua shuai shuan shuang shui shun shuo",
            "ran rang rao re ren reng ri rong rou ru rua ruan rui run ruo",
            "za zai zan zang zao ze zei zen zeng zi zong zou zu zuan zui zun zuo",
            "ca cai can cang cao ce cen ceng ci cong cou cu cuan cui cun cuo",
            "sa sai san sang sao se sen seng si song sou su suan sui sun suo",
            "ya yan yang yao ye yi yin ying yo yong you yu yuan yue yun",
            "wa wai wan wang wei wen weng wo wu",
        ]
        return Set(groups.flatMap { $0.split(separator: " ").map(String.init) })
    }()

    static var count: Int { syllables.count }

    /// 能完整切成音节（撇号是音节分隔，每一段都要能切开）。xian、xi'an、nihao 是；json、app、nihaom 不是
    static func isFull(_ text: String) -> Bool {
        let pieces = text.lowercased().split(separator: "'", omittingEmptySubsequences: true)
        guard !pieces.isEmpty else { return false }
        return pieces.allSatisfy { piece in
            let c = Array(piece)
            // ok[i]：前 i 个字母能完整切开。最长的音节 6 个字母（zhuang、chuang、shuang）
            var ok = [true] + Array(repeating: false, count: c.count)
            for end in 1...c.count {
                for len in 1...min(6, end) where ok[end - len] && syllables.contains(String(c[(end - len)..<end])) {
                    ok[end] = true
                    break
                }
            }
            return ok[c.count]
        }
    }
}
