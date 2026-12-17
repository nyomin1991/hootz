import Foundation

/// Deterministic synthetic meeting corpus for offline QC of meeting history search.
///
/// Everything here is invented for testing. All speakers, projects, suppliers,
/// companies, and neighborhoods are fictional, and no transcript contains personal
/// data; any resemblance to real people or companies is coincidental.
///
/// The corpus is stable by construction: 36 meetings across five fictional
/// projects, with fixed UUIDs and fixed UTC creation dates from 2026-10-05
/// through 2026-12-11. Nothing is randomized, so every run sees identical data.
///
/// Contents at a glance:
/// - Kestrel (9): wireless earbuds, pilot build, supplier, battery, deadlines.
/// - Marlin (8): mobile banking app redesign, compliance, launch.
/// - Aurora (7): analytics dashboard, pricing, latency, beta scope.
/// - Bramble (6): grocery delivery pilot, cold chain, couriers, refunds.
/// - Lantern (6): localization platform, glossary freeze, release trains.
///
/// Language mix: 17 English-only meetings, 8 Mandarin-dominant, 8 naturally
/// code-switched (zh-CN passes with embedded English), 1 bilingual two-pass
/// meeting, 1 meeting with no passes, and 1 pass with empty text. Transcript
/// lines are stamped in the same N.Ns format the transcriber emits.
///
/// The corpus deliberately includes recurring decisions re-stated across
/// meetings, spoken corrections and negations, near-match distractors
/// (Winnie vs. an absent Wendy, 49 vs. 94 dollars, five vs. fifty units),
/// and facts that are never discussed (a cloud migration, funding in
/// Mandarin) so both missed and missing retrieval stay testable.
enum BetaFixtures {
    /// One literal search query plus the expected first search result.
    ///
    /// Retrieval contract, matching `MeetingHistoryView.results(in:matching:)`:
    /// - `query` is matched as a literal, case-insensitive substring of a
    ///   pass's text first, then of the meeting title.
    /// - Results are ordered newest first, so `expectedMeetingTitle` is the
    ///   title of the FIRST result. Some queries intentionally match several
    ///   meetings; the fixed dates make the newest-first winner deterministic.
    /// - `expectedMeetingTitle == nil` means the query must return no results.
    /// - `expectedExcerpt` must appear inside the preview excerpt of the first
    ///   result; nil when no preview is expected (title-only matches).
    ///
    /// Checks are keyword-literal by design; they do not assert semantic or
    /// generated-article retrieval.
    struct Check {
        let query: String
        let expectedMeetingTitle: String?
        let expectedExcerpt: String?
    }

    // MARK: - Project Kestrel (fictional wireless earbuds)

    static let meetings: [MeetingRecord] = [
        /// Kick-off: team roster, keep-the-API decision, 12 microphone array.
        MeetingRecord(
            id: UUID(uuidString: "EDEDA248-600B-48FD-8453-45793473A582")!,
            title: "Kestrel kick-off and scope",
            createdAt: Date(timeIntervalSince1970: 1_791_191_700),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 71.4,
                    text: "[0.0s] Okay, so this is the official kick-off for Project Kestrel, the wireless earbuds program.\n[6.5s] Priya is the PM, Tom runs hardware, Grace owns firmware, and Devon leads QA.\n[14.1s] First decision: we keep the public API from the earlier prototype and we remove the export button.\n[22.8s] The industrial design is settled. Kestrel uses a 12 microphone array, six per earbud, for adaptive noise cancellation.\n[33.1s] Tom, can you confirm the mic supplier samples arrive before the next sync?\n[39.9s] Battery target is 8.5 hours of playback per charge, and the charging case adds three full recharges.\n[49.6s] We are not chasing active cancellation above 38 decibels for the first release.\n[57.2s] Devon, please draft the QA exit criteria by Friday.\n[62.4s] Let's reconvene next Monday at the same time."
                )
            ]
        ),
        /// Acoustic review in Mandarin: mic array, gain, leak-test yield, rumor negation.
        MeetingRecord(
            id: UUID(uuidString: "EA12DA1B-C3D2-4779-895C-3EAAB866D98F")!,
            title: "Kestrel acoustic review",
            createdAt: Date(timeIntervalSince1970: 1_791_554_400),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 66.8,
                    text: "[0.0s] 好的，今天看一下Kestrel的声学测试结果。\n[6.2s] 陈工说新的麦克风阵列在风噪场景下表现不错，降噪量稳定在38分贝。\n[15.7s] 通话场景的拾音距离还是偏短，建议把通话麦克风的增益再调高2个分贝。\n[24.4s] Grace那边固件这周会出新的参数版本，下周一可以复测。\n[31.9s] 泄漏测试有3台样机不合格，比例是百分之五，在可接受范围内。\n[40.6s] 注意，量产版不改麦克风数量，还是12个，别听传闻说会改成10个。\n[49.8s] 下次声学评审安排在十一月初。"
                )
            ]
        ),
        /// Supplier call, code-switched: Hengyu Precision yield, cost correction.
        MeetingRecord(
            id: UUID(uuidString: "A43B6B85-6EBF-4156-871A-A5E994B9336D")!,
            title: "Kestrel charging case supplier call",
            createdAt: Date(timeIntervalSince1970: 1_791_975_600),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 84.2,
                    text: "[0.0s] 下午好，今天跟临州恒宇精密对一下充电盒的量产准备。\n[7.3s] Grace和Tom都在，供应商那边是杨经理。\n[13.6s] 恒宇上周的良率是99.2%，比目标高了0.7个百分点，很稳定。\n[22.1s] 杨经理说注塑周期可以压缩到42秒，但是阳极氧化那道工序还要再加2个人。\n[31.4s] 报价这块，单件成本是4.87美金，不是4.37美金，汇率按6.9来算。\n[40.9s] Tom asked about the tooling lead time, and Ms. Yang confirmed 8 weeks for the second cavity.\n[49.5s] 我们先付30%的模具定金，剩下的在T1样件验收之后付。\n[57.2s] Priya说下个sprint会把charging case的DFM报告加进tracker。\n[65.8s] 好，那今天就到这里，明天发会议纪要。"
                )
            ]
        ),
        /// Battery review: discharge curves, fast charge, cycling owner, negation.
        MeetingRecord(
            id: UUID(uuidString: "40C4C147-5374-4DEB-8E86-8B048B531A68")!,
            title: "Kestrel battery review",
            createdAt: Date(timeIntervalSince1970: 1_792_492_200),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 77.9,
                    text: "[0.0s] Quick battery review for Kestrel. Grace, where are we on the discharge curves?\n[7.2s] The cell hits 8.5 hours of playback at 50 percent volume, which meets the target.\n[15.8s] Fast charging gets us to 80 percent in 15 minutes, but only if we keep the thermal ceiling at 42 degrees.\n[25.6s] Tom, the battery test still needs an owner. Can QA take the cycling rig?\n[33.4s] Devon agreed to run the 300 cycle test and report every Friday.\n[40.1s] We are not raising the cell capacity to 90 milliamp hours for this release. 60 is enough.\n[49.8s] The charging case adds three full recharges, same as we said at kick-off.\n[57.3s] Action item: confirm the cycle life report with the cell vendor by November 6.\n[66.4s] That is it for battery. Thanks, everyone."
                )
            ]
        ),
        /// Pilot batch in Mandarin: five units, not fifty; second batch of 100.
        MeetingRecord(
            id: UUID(uuidString: "3A3B1582-6038-4B98-88CC-BDAD2F6046E0")!,
            title: "Kestrel pilot batch planning",
            createdAt: Date(timeIntervalSince1970: 1_793_115_900),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 58.3,
                    text: "[0.0s] 讲一下试产批次。第一批先做五台，不是五十台，大家别再传错了。\n[8.6s] 五台样机全部走手工装配，主要验证充电触点和合页的装配顺序。\n[17.2s] 林伟负责排装配工序，周五之前给出工位安排。\n[24.7s] 物料方面，恒宇的充电盒外壳到货时间是十一月十号左右。\n[32.9s] Devon说QA会全程跟线，每一台都要跑完整的声学和电池测试。\n[41.5s] 如果五台全部通过，第二批再放大到一百台。\n[48.0s] 会议纪要今天下班前发出来。"
                )
            ]
        ),
        /// Firmware OTA plan, code-switched: staged rollout, Kestrel Mini distractor.
        MeetingRecord(
            id: UUID(uuidString: "24234D01-7EC5-45B6-87BC-3FBF1468E3CB")!,
            title: "Kestrel firmware OTA plan",
            createdAt: Date(timeIntervalSince1970: 1_793_721_600),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 63.5,
                    text: "[0.0s] 今天对固件的OTA升级方案。Grace说灰度先放10%的用户。\n[8.4s] 灰度期间crash-free率要保持在99.5%以上，低于这个数就自动回滚。\n[17.1s] Kestrel Mini不带ANC，固件分支要分开维护，这个别搞混。\n[25.8s] OTA的包体积控制在2.4兆以内，超过就要裁掉语音资源。\n[33.2s] Tom说服务器端下周三准备好签名服务。\n[40.7s] 如果一切顺利，全量推送到明年一月中旬。\n[47.9s] Okay, Grace will update the rollout plan in the shared tracker. 下次同步时间周四。"
                )
            ]
        ),
        /// Schedule lock: deadline correction December 18, not December 8.
        MeetingRecord(
            id: UUID(uuidString: "B7E78942-F449-4190-8DD4-0AC54DF04414")!,
            title: "Kestrel schedule and deadline review",
            createdAt: Date(timeIntervalSince1970: 1_794_303_000),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 69.0,
                    text: "[0.0s] We need to lock the pilot schedule today. The pilot units ship on December 18, not December 8.\n[8.7s] December 8 was the old placeholder, so please ignore any calendar invite that still says the 8th.\n[17.3s] QA exit criteria are due to Devon by December 11, which gives a full week of buffer.\n[25.9s] Grace needs the release firmware branch frozen by December 4.\n[33.6s] Tom confirmed the packaging line can start on December 14.\n[41.2s] If anything slips more than two days, we drop the second color and ship black only.\n[49.5s] Priya will send the updated schedule tonight.\n[56.8s] To repeat, the hard deadline is December 18. No further changes."
                )
            ]
        ),
        /// Risk review, bilingual two-pass: same meeting, en-US and zh-CN passes.
        MeetingRecord(
            id: UUID(uuidString: "6AB2AA26-73DD-4CA6-8CEF-D71094C216D8")!,
            title: "Kestrel risk review",
            createdAt: Date(timeIntervalSince1970: 1_795_526_100),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 82.1,
                    text: "[0.0s] Risk review for Kestrel, one week before the schedule lock.\n[6.4s] Top risk is still the charging contact wear test, which is yellow.\n[13.9s] Tom says the supplier added a gold plating step, and retest results are due Wednesday.\n[22.0s] Second risk: the noise cancellation tuning for the small ear geometry might slip a week.\n[30.3s] Mitigation is to ship the first firmware with the fallback tuning profile.\n[38.1s] Devon flagged that the mic regression from last month is closed. All 12 mics in the array pass now.\n[46.7s] Priya asked everyone to log residual risks in the tracker by Thursday.\n[54.2s] We will do a go or no-go call next Tuesday with the leadership team.\n[61.9s] Thanks, everyone. Short meeting, but the risks are clear."
                ),
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 74.6,
                    text: "[0.0s] 风险评审，离试产还有三周，重点过两项。\n[6.8s] 第一，充电触点的磨损测试还是黄灯，恒宇加了镀金工序，周三出复测结果。\n[16.4s] 第二，小耳廓的降噪调参可能要延一周，先用备用的调参档案上线。\n[25.0s] 上个月的麦克风回归问题已经关闭，12个麦克风全部通过。\n[32.7s] 所有遗留风险周四之前登记到tracker里。\n[38.9s] 下周二和管理层做go or no-go的决定。\n[45.3s] 就这些，散会。"
                )
            ]
        ),
        /// Pilot readiness: re-affirms the keep-the-API decision from kick-off.
        MeetingRecord(
            id: UUID(uuidString: "017E9019-E608-4426-8C60-A2AB4C52C28A")!,
            title: "Kestrel pilot readiness review",
            createdAt: Date(timeIntervalSince1970: 1_796_724_000),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 75.4,
                    text: "[0.0s] Pilot readiness review. We still keep the public API, and the export button stays out of the build.\n[8.2s] That decision from kick-off has not changed, so please stop asking for the export button back.\n[16.6s] All five pilot units passed acoustic and battery tests, so the second batch of one hundred units is approved.\n[26.0s] Devon signed the QA exit criteria yesterday, one day ahead of schedule.\n[34.3s] Packaging starts Monday, and the pilot units ship on the locked deadline of next Friday.\n[43.1s] Grace froze the firmware branch, and OTA will follow the staged rollout plan.\n[51.8s] Priya thanked the team and asked for a short retro after the holidays.\n[60.2s] Next sync is the pilot retro on January 5."
                )
            ]
        ),

        // MARK: - Project Marlin (fictional mobile banking app redesign)

        /// Kick-off: roster, onboarding shrink, dark mode in, insights widget cut.
        MeetingRecord(
            id: UUID(uuidString: "406AE71E-930E-41E0-8361-8C31EC225848")!,
            title: "Marlin app redesign kick-off",
            createdAt: Date(timeIntervalSince1970: 1_791_280_800),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 67.2,
                    text: "[0.0s] Welcome to the Marlin kick-off. Marlin is the redesign of the Corvale mobile banking app.\n[8.3s] Elaine is the PM, Ravi and Mengyao lead design, Karl owns backend, and Sana covers compliance.\n[17.1s] The onboarding flow shrinks from seven screens to five, and every screen needs a plain-language summary.\n[26.4s] Dark mode is in scope for launch, but the spending insights widget is cut.\n[33.9s] Karl, the KYC calls to the identity service need to land under 900 milliseconds.\n[42.2s] Sana reminded us that every copy change after the freeze needs a compliance review.\n[50.6s] Design review is Thursday, and the working file stays in the shared folder.\n[58.1s] Elaine will publish the timeline in the roadmap doc."
                )
            ]
        ),
        /// Compliance review in Mandarin: KYC step, AML traceability, deadline.
        MeetingRecord(
            id: UUID(uuidString: "07158C21-249E-4A76-8061-9B1298EBFE42")!,
            title: "Marlin compliance review",
            createdAt: Date(timeIntervalSince1970: 1_791_883_800),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 72.0,
                    text: "[0.0s] 今天过Marlin的合规要求，Sana的团队列了六项必须改的点。\n[8.7s] 开户流程要加一步KYC，身份核验的文档必须清晰可读，不能只靠截图。\n[18.3s] 转账限额的提示要在确认页再展示一次，现在的版本漏了。\n[26.5s] 反洗钱的模型分数要在30天内可以回溯，日志由Karl的团队保存。\n[35.8s] 隐私政策更新要过法务，中文翻译也要给Sana确认一遍。\n[44.7s] Elaine说下次评审把KYC的截图流程一起过一遍。\n[52.4s] 所有问题在十一月十四号之前关闭。"
                )
            ]
        ),
        /// Transfer cut-off, code-switched: 3 p.m. correction, batch window negation.
        MeetingRecord(
            id: UUID(uuidString: "45876A0F-CDEF-4331-88F4-8B84AA867F00")!,
            title: "Marlin transfer cut-off alignment",
            createdAt: Date(timeIntervalSince1970: 1_792_593_000),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 61.7,
                    text: "[0.0s] 对一下转账截单时间。截单是下午三点，不是下午四点，上周的纪要写错了。\n[8.9s] 下午三点之后发起的转账，顺延到第二个工作日清算。\n[16.4s] Karl说清算batch的任务窗口是15分钟，别再传是50分钟。\n[25.1s] Mengyao要在确认页加一个明显的cut-off提醒，文案中英双语。\n[33.8s] Sana说这个提醒是合规要求，不是可选的nice-to-have。\n[41.2s] Elaine will update the FAQ and the app store description this week.\n[48.6s] 好，这个问题close了。"
                )
            ]
        ),
        /// Savings rate: 4.35 percent correction, tiering, live-rate endpoint.
        MeetingRecord(
            id: UUID(uuidString: "74C4917E-1948-40E0-84D8-959AF046F80C")!,
            title: "Marlin savings rate review",
            createdAt: Date(timeIntervalSince1970: 1_793_186_100),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 58.9,
                    text: "[0.0s] Savings feature review. The headline rate is 4.35 percent APY, not 3.45.\n[7.4s] The 3.45 number was last year's teaser rate, and marketing must not reuse it.\n[15.8s] The rate applies to balances under 25,000 dollars. Above that, the tier drops to 3.9.\n[24.1s] Ravi asked for the disclosure to sit above the fold on the rate screen.\n[31.7s] Sana confirmed the disclosure language with legal on Tuesday.\n[38.9s] Karl's endpoint returns the live rate, so the app never hardcodes 4.35.\n[46.2s] Mengyao will prototype the rate card before the design review."
                )
            ]
        ),
        /// Design walkthrough, code-switched: five screens, contrast correction.
        MeetingRecord(
            id: UUID(uuidString: "D6B13ECE-A10F-4D47-8AA1-D0AE61D40BBC")!,
            title: "Marlin design walkthrough",
            createdAt: Date(timeIntervalSince1970: 1_793_804_400),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 66.4,
                    text: "[0.0s] 设计走查，Mengyao带着大家过新的开户流程。\n[6.9s] 新流程只有五个screen，比旧版少两个，每一步都可以回退。\n[14.8s] Mengyao说CTA按钮在深色模式下对比度只有2.9比1，不达标，要改成4.5比1。\n[24.3s] 人脸识别的loading态要加动效，平均等待时间是三秒半。\n[32.0s] Ravi建议把progress indicator改成胶囊型，跟新的设计语言统一。\n[40.6s] Elaine说可用性测试安排在下周三，找八位用户，四位老客户四位新客户。\n[50.1s] Walkthrough notes will go into the design doc today."
                )
            ]
        ),
        /// Submission window: November 19-26, compliance sign-off, KYC latency win.
        MeetingRecord(
            id: UUID(uuidString: "FA40C939-669A-4827-8BD2-1A7DC9AE1304")!,
            title: "Marlin submission window review",
            createdAt: Date(timeIntervalSince1970: 1_794_480_300),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 70.6,
                    text: "[0.0s] App store submission planning for Marlin. Our submission window opens November 19 and closes November 26.\n[9.2s] We aim to submit on the 20th to keep two days of review buffer.\n[16.5s] Sana needs the final compliance sign-off by November 17, and there is no flexibility there.\n[25.0s] Karl finished the identity service caching, and KYC now lands under 700 milliseconds.\n[33.4s] One open issue: the rate screen still shows the placeholder in the Canadian locale.\n[41.8s] Mengyao will fix the placeholder artwork before the build is cut.\n[49.3s] If review runs long, launch moves from December 2 to December 4. That is the only acceptable slip.\n[58.7s] Elaine will confirm the submission slot tomorrow."
                )
            ]
        ),
        /// Launch retrospective in Mandarin: activation gain, top complaint.
        MeetingRecord(
            id: UUID(uuidString: "7242CA5B-83FC-4F4C-8443-68FFCA6D802C")!,
            title: "Marlin上线复盘",
            createdAt: Date(timeIntervalSince1970: 1_796_377_500),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 64.1,
                    text: "[0.0s] 上周四上线，今天简单复盘一下Marlin。\n[6.1s] 上线当天凌晨有一个清算batch的告警，15分钟就恢复了，没有影响截单。\n[14.2s] 应用商店审核用了36个小时，比预留的buffer少。\n[21.9s] 新的开户流程转化率提升了12个百分点，KYC的失败率下降到1.8%。\n[30.4s] 老客户投诉最多的还是深色模式下的对账单配色，Mengyao这周会调。\n[38.7s] Elaine说下一步做spending insights，就是kick-off时砍掉的那个功能，明年一季度再立项。\n[47.6s] 感谢大家，项目复盘文档周内归档。"
                )
            ]
        ),
        /// Launch metrics: cut-off rule is final, negation of reverting to 4 p.m.
        MeetingRecord(
            id: UUID(uuidString: "ED38C6CF-1E7C-497D-81E5-0A4729D43DB4")!,
            title: "Marlin launch metrics review",
            createdAt: Date(timeIntervalSince1970: 1_796_833_800),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 62.7,
                    text: "[0.0s] Two weeks after launch, activation is up 12 percent and support volume is flat.\n[7.9s] The top support ticket is the transfer cut-off reminder, which people expected at 4 p.m. instead of 3.\n[16.3s] We will not move the cut-off back to 4 p.m. The 3 p.m. rule is final.\n[24.0s] Karl suggested a second reminder 30 minutes before the cut-off.\n[31.6s] The savings rate screen converts at 9.2 percent, above the 7 percent goal.\n[39.4s] Sana flagged one compliance ticket about the disclosure font size, fixed in build 41.\n[47.0s] Elaine closed the meeting with thanks and set the next metrics review for January."
                )
            ]
        ),

        // MARK: - Project Aurora (fictional analytics dashboard)

        /// Kick-off: latency budget 300ms, beta scope, roster.
        MeetingRecord(
            id: UUID(uuidString: "12165092-0DB0-4796-8FBC-3F1B2A38DC35")!,
            title: "Aurora analytics kick-off",
            createdAt: Date(timeIntervalSince1970: 1_791_370_800),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 68.3,
                    text: "[0.0s] Aurora is the new analytics dashboard for our enterprise customers. Derek is the PM.\n[8.1s] Hana owns chart rendering, Lu owns the data layer, Ada runs the pipelines, and Marcus covers sales.\n[16.7s] The latency budget for the first screen is 300 milliseconds end to end.\n[24.5s] The dashboard must render 10 charts in parallel without freezing the browser tab.\n[32.9s] Scope for the beta: line charts, bar charts, and the cohort table. Maps are out.\n[41.3s] Marcus asked for a demo tenant that resets nightly.\n[48.8s] Derek will publish the beta rollout plan next week.\n[56.1s] We meet every Tuesday at 10."
                )
            ]
        ),
        /// Latency working session, code-switched: 300ms to 280ms, do not promise 250.
        MeetingRecord(
            id: UUID(uuidString: "B03C9B6A-6987-4196-86E7-DED9CADF5294")!,
            title: "Aurora latency working session",
            createdAt: Date(timeIntervalSince1970: 1_792_073_700),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 73.8,
                    text: "[0.0s] 专项攻latency。Hana把首屏渲染从300ms降到了280ms，还差20ms。\n[8.6s] Lu说查询层面可以用增量缓存，命中率预估85%。\n[17.2s] 蜂窝图先不做，相关的computation移到后台任务。\n[25.4s] Ada那边的pipeline凌晨两点跑批，数据新鲜度是4小时。\n[34.1s] Hana说280ms在低端安卓机上是极限，别承诺250ms。\n[43.0s] Derek said the 300ms budget still stands for the contract SLA, so 280 is comfortable.\n[51.8s] 下周二对缓存灰度的开关配置。"
                )
            ]
        ),
        /// Pricing alignment: 49 dollars per seat, not 94; tiers and discounts.
        MeetingRecord(
            id: UUID(uuidString: "2340A613-2AC2-4680-8D08-251FA92DE71C")!,
            title: "Aurora pricing alignment",
            createdAt: Date(timeIntervalSince1970: 1_792_663_200),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 59.5,
                    text: "[0.0s] Pricing alignment for Aurora. The enterprise tier is 49 dollars per seat, not 94.\n[7.8s] The 94 figure came from a transposed spreadsheet column. Please purge it from every deck.\n[15.6s] The free tier stays at three seats, and the growth tier is 19 dollars per seat.\n[23.4s] Marcus says procurement at our biggest account already signed at 49 per seat.\n[31.1s] Annual billing gets a 10 percent discount, but we do not do custom floors below 30 seats.\n[39.7s] Derek will update the pricing page and the order form today.\n[47.2s] We revisit pricing in Q2 next year, not before."
                )
            ]
        ),
        /// CSV export limits and SOC 2 scope; ISO 27001 explicitly rejected.
        MeetingRecord(
            id: UUID(uuidString: "75293AE8-E835-427B-8196-EDCDDE241F9A")!,
            title: "Aurora CSV export and SOC 2 scope",
            createdAt: Date(timeIntervalSince1970: 1_793_885_400),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 74.9,
                    text: "[0.0s] Two topics: CSV export and SOC 2 scope for Aurora.\n[6.7s] CSV export ships in the beta, limited to 100,000 rows per download.\n[14.4s] Exports above the limit fail with a clear message instead of a silent truncation.\n[22.1s] Lu asked for a background job with an email link, and Hana agreed to scope it.\n[30.3s] On SOC 2, Marcus needs the audit window to start January 15.\n[38.6s] Ada confirmed the logging pipeline retains events for 400 days.\n[46.9s] We are not pursuing ISO 27001 this year. SOC 2 only.\n[54.2s] Derek will book the auditor walkthrough for mid January."
                )
            ]
        ),
        /// Regression triage in Mandarin: 23 defects, P1 must be zero before beta.
        MeetingRecord(
            id: UUID(uuidString: "8E6EA946-0E87-4504-861D-B2E7601A5040")!,
            title: "Aurora regression triage",
            createdAt: Date(timeIntervalSince1970: 1_794_582_900),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 66.6,
                    text: "[0.0s] 回归测试第三轮，总共发现了23个缺陷，其中3个是P1。\n[7.8s] 中文界面的日期格式错了，显示成美式格式，Lu今天修。\n[16.2s] 图表在缩放到80%的时候会重叠，Hana周五给修复版本。\n[24.7s] CSV导出在中文文件名下会乱码，改成UTF-8编码就好。\n[32.3s] cohort表格的分页在最后一页会丢一行数据。\n[39.6s] Derek说P1必须在beta前清零，P2可以带病上线但要写known issues。\n[48.1s] 明天下午回归第四轮。"
                )
            ]
        ),
        /// Enterprise tier check-in: 49 per seat re-affirmed, 280ms is the number.
        MeetingRecord(
            id: UUID(uuidString: "050DCB05-D1B9-4B2D-8F9B-455E44C4EDBB")!,
            title: "Aurora enterprise tier check-in",
            createdAt: Date(timeIntervalSince1970: 1_795_606_200),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 63.2,
                    text: "[0.0s] Enterprise tier check-in ahead of the beta. The price is still 49 per seat.\n[6.9s] Marcus closed the renewal with the biggest account at 49 per seat for 400 seats.\n[15.1s] The latency number to quote in the deck is 280 milliseconds. Do not quote 300 in new slides.\n[23.7s] Hana shipped the chart virtualization, and the 10 chart dashboard now loads in 270.\n[32.4s] Derek asked for the beta readiness doc by Thursday.\n[39.8s] We are not adding maps to the beta, even though two customers asked.\n[47.3s] Next check-in is Monday, then we freeze the beta scope."
                )
            ]
        ),
        /// Edge case: title only, no transcript passes were ever saved.
        MeetingRecord(
            id: UUID(uuidString: "BD809E11-A497-4089-86A1-6B663F145740")!,
            title: "Aurora chart outage postmortem",
            createdAt: Date(timeIntervalSince1970: 1_796_893_200),
            passes: []
        ),

        // MARK: - Project Bramble (fictional grocery delivery pilot)

        /// Pilot kick-off: 45-minute promise, not 55; roster and launch date.
        MeetingRecord(
            id: UUID(uuidString: "30415E5F-76F3-4C27-80A2-633311281B76")!,
            title: "Bramble pilot kick-off",
            createdAt: Date(timeIntervalSince1970: 1_791_452_700),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 71.1,
                    text: "[0.0s] Bramble is our grocery delivery pilot in the Maple Grove neighborhood.\n[7.8s] Nadia is the PM, Felix runs ops, Winnie handles marketing, and Ben covers logistics.\n[15.6s] The delivery promise for the pilot is 45 minutes, not 55 minutes. Repeat after me: 45.\n[23.9s] 45 minutes from order confirmation to doorstep, measured by the courier app.\n[32.2s] Ben will recruit 12 couriers for the launch roster and keep 3 on standby.\n[40.4s] Felix sets the cold chain threshold at 4 degrees Celsius for chilled goods.\n[48.7s] Winnie's flyers go out the week before launch, capped at 2,000 households.\n[57.0s] Pilot launch date is November 13. Nadia will send the runbook Friday."
                )
            ]
        ),
        /// Cold chain review in Mandarin: temperature bands, over-temp refunds.
        MeetingRecord(
            id: UUID(uuidString: "33881619-9709-4BA2-8AEC-6FBAA8D8AB14")!,
            title: "Bramble cold chain review",
            createdAt: Date(timeIntervalSince1970: 1_792_166_400),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 67.7,
                    text: "[0.0s] 冷链专项。冷藏品的温度区间是2到8度，冷冻品是零下18度以下。\n[9.3s] 上周的温度记录里有两单超温，一单是冷饮，一单是酸奶，都做了全额退款。\n[18.1s] 保温箱的预冷时间从30分钟压缩到20分钟，Felix已经和供应商确认了。\n[26.8s] 骑手的保温箱要贴温度贴纸，颜色变了就要换箱子，不能继续用。\n[35.4s] Winnie下周会在宣传页上写清楚冷链标准，避免过度承诺。\n[43.9s] 温度日志保存90天，质量小组每周抽查10单。\n[52.2s] 下次冷链例会还是周五。"
                )
            ]
        ),
        /// Courier shift planning, code-switched: standby roster 3, not 5.
        MeetingRecord(
            id: UUID(uuidString: "9451FED5-5B5F-4246-8939-330B5E884799")!,
            title: "Bramble courier shift planning",
            createdAt: Date(timeIntervalSince1970: 1_793_281_500),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 64.8,
                    text: "[0.0s] 骑手排班。晚高峰的运力缺口是4个人，Ben这周要补齐。\n[7.6s] 周末的shift换成两班倒，中午11点到3点，下午4点到9点。\n[16.3s] Felix说雨天每单加3块钱的补贴，恶劣天气自动触发。\n[24.9s] Winnie会在群里发下周的排班表，骑手可以在app里自己换班。\n[33.1s] 新骑手的onboarding流程缩短到两天，第一天跟车，第二天独立跑。\n[41.7s] Ben said the standby roster stays at 3 couriers, not 5. We tested 5 last month and the idle cost was too high.\n[51.4s] 好，排班这块没有其他问题就散会。"
                )
            ]
        ),
        /// Refunds policy: 48-hour window, automatic credit, abuse review.
        MeetingRecord(
            id: UUID(uuidString: "E51F0FF7-D3EB-424B-88E7-20C8BA4A33B5")!,
            title: "Bramble refunds policy review",
            createdAt: Date(timeIntervalSince1970: 1_793_960_100),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 60.6,
                    text: "[0.0s] Refunds policy for the Bramble pilot. The refund window is 48 hours from delivery, no exceptions.\n[8.4s] Late deliveries over the 45 minute promise get a 5 dollar credit automatically.\n[16.1s] We do not charge a restocking fee for returned chilled items under 10 dollars.\n[23.8s] Winnie asked for the policy in plain language on the order confirmation screen.\n[31.2s] Felix will wire the automatic credit into the courier app this sprint.\n[38.9s] Refund abuse above three claims a month goes to manual review by Ben.\n[46.4s] The policy takes effect with the pilot launch."
                )
            ]
        ),
        /// Edge case: a pass ran, but no final speech was recognized.
        MeetingRecord(
            id: UUID(uuidString: "0C0E5FB4-9BF6-4009-8421-457AAD824EC9")!,
            title: "Bramble courier huddle",
            createdAt: Date(timeIntervalSince1970: 1_795_015_800),
            passes: [
                MeetingTranscriptPass(locale: "en-US", seconds: 58.2, text: "")
            ]
        ),
        /// Pilot retro: 91 percent on-time, promise and refund window re-affirmed.
        MeetingRecord(
            id: UUID(uuidString: "9CBFDCA6-3B11-4CBA-8ACD-3B285D6A3B79")!,
            title: "Bramble pilot retro",
            createdAt: Date(timeIntervalSince1970: 1_796_997_600),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 76.3,
                    text: "[0.0s] Bramble pilot retro. On-time rate was 91 percent against the 45 minute promise.\n[7.6s] We keep the 45 minute promise for the next phase. It is not moving to 55.\n[15.2s] Cold chain compliance was 98 percent, with two over-temperature orders, both refunded.\n[23.4s] Courier retention was 10 of 12, so Ben's roster plan worked.\n[31.7s] The 48 hour refund window stays, and the 5 dollar credit auto-fired 214 times.\n[40.1s] Winnie's household survey showed 87 percent would order again.\n[48.6s] We expand to a second neighborhood in January, pending funding review.\n[56.3s] Thanks, team. Nadia will file the retro summary tomorrow."
                )
            ]
        ),

        // MARK: - Project Lantern (fictional localization platform)

        /// Kick-off: translation memory locales, release train cadence.
        MeetingRecord(
            id: UUID(uuidString: "FC328ADB-2222-48B1-8EF2-EB7D13982C17")!,
            title: "Lantern localization kick-off",
            createdAt: Date(timeIntervalSince1970: 1_791_801_000),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 69.4,
                    text: "[0.0s] Lantern is our internal localization platform. Yaling is the PM, Wen and Jules are the engineers, and Maren leads QA.\n[9.6s] Lantern replaces the spreadsheet workflow for translating release notes and UI strings.\n[18.3s] The translation memory covers English, Simplified Chinese, and Japanese at launch.\n[26.7s] Jules owns the glossary service, and Wen builds the string pipeline.\n[34.9s] Maren wants pseudoloc testing in every release train so we catch text overflow early.\n[43.1s] The release train is every two weeks, aligned with the platform team.\n[51.5s] Yaling will draft the glossary freeze policy by the end of October."
                )
            ]
        ),
        /// Glossary freeze in Mandarin: November 20, not November 2.
        MeetingRecord(
            id: UUID(uuidString: "E97059DB-37DC-469F-8AD5-117459C9B9F1")!,
            title: "Lantern术语表冻结评审",
            createdAt: Date(timeIntervalSince1970: 1_793_025_900),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 62.9,
                    text: "[0.0s] 术语表冻结评审。冻结日期是十一月二十号，不是十一月二号，法务改过时间了。\n[9.2s] 十一月二十号之后，中英日三份术语表都不允许改动，改一个词要走审批。\n[18.7s] 现在还有14个术语没有定稿，Wen本周清完。\n[26.3s] Maren提醒日文的敬语等级要单独标注，不能并成一条。\n[34.9s] Jules会把术语表的版本号写进release notes。\n[42.1s] 冻结以后新词先走临时词库，等下个季度再合并。\n[49.4s] 下次评审安排在冻结当天下午。"
                )
            ]
        ),
        /// Pseudoloc triage, code-switched: overflow findings, train gate.
        MeetingRecord(
            id: UUID(uuidString: "79FA5A74-C8A1-4F43-8C58-650621E99CAF")!,
            title: "Lantern pseudoloc triage",
            createdAt: Date(timeIntervalSince1970: 1_793_636_100),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 58.5,
                    text: "[0.0s] pseudoloc测试发现了6处UI溢出，最长的一条是德语占位串，超宽40%。\n[8.8s] Jules说字符串管道会自动标记超宽的key，QA不用逐个肉眼查。\n[17.5s] 有两个按钮文案在中文下会换行，Maren已经改了布局约束。\n[25.9s] 翻译记忆库的匹配率是78%，比上个月高了6个百分点。\n[34.2s] Yaling说溢出问题清零以后，release train才放行。\n[41.6s] The overflow fixes ship in train 14 next Thursday.\n[48.0s] 好，今天先这样。"
                )
            ]
        ),
        /// Freeze follow-through in English: freeze held, requests rejected.
        MeetingRecord(
            id: UUID(uuidString: "CBFE8189-C603-4A3F-8827-81CABB732076")!,
            title: "Lantern freeze follow-through",
            createdAt: Date(timeIntervalSince1970: 1_794_826_800),
            passes: [
                MeetingTranscriptPass(
                    locale: "en-US", seconds: 65.3,
                    text: "[0.0s] Follow-up on the glossary freeze. The glossary froze on November 20 as planned.\n[8.1s] Maren verified the Japanese honorific levels are tagged separately.\n[16.4s] Two late change requests came in, and both were rejected under the freeze policy.\n[24.8s] Jules wired glossary versions into the release notes, so every train is traceable.\n[33.2s] New terms go to the temporary pool and merge next quarter.\n[41.7s] The translation memory match rate improved from 72 to 78 percent.\n[50.3s] Yaling thanked the team and closed the freeze milestone."
                )
            ]
        ),
        /// Release train sync in Mandarin: train 15, Japanese fonts deferred.
        MeetingRecord(
            id: UUID(uuidString: "C9806A67-01D7-4BDC-8C20-7FB0A1B123EE")!,
            title: "Lantern release train sync",
            createdAt: Date(timeIntervalSince1970: 1_795_438_800),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 61.2,
                    text: "[0.0s] 发布火车同步。当前的车次是第15班，双周一次，周四发车。\n[7.9s] Wen说车次15包含中文字体的子集化，包体积能减300KB。\n[16.6s] 车次16的scope还开着，Yaling倾向只放bug修复，不放新功能。\n[25.2s] Maren要求每班车都要过pseudoloc，不然不放行。\n[33.8s] 日文的字体问题推迟到车次17，供应商的授权文件还没到。\n[42.5s] 发布日历已经共享给三条产品线，以后别再用旧的链接。\n[50.9s] 下次发车是下周四上午十点。"
                )
            ]
        ),
        /// Year-end planning, code-switched: 24 trains, Japanese glossary due Dec 15.
        MeetingRecord(
            id: UUID(uuidString: "014F806E-DA44-479C-8A7E-5CFA293E438C")!,
            title: "Lantern year-end planning",
            createdAt: Date(timeIntervalSince1970: 1_796_312_700),
            passes: [
                MeetingTranscriptPass(
                    locale: "zh-CN", seconds: 68.7,
                    text: "[0.0s] 年底收尾会。今年Lantern支持了三条产品线，一共跑了24班车。\n[9.1s] 明年的重点是韩文和越南文，Yaling说人力预算下周给答复。\n[18.6s] Jules提议把translation memory做成共享服务，其他团队可以复用。\n[27.4s] Maren说QA的回归脚本明年要加越南文的字形检查。\n[36.0s] 日文术语表的年度更新截止是十二月十五号，别拖到假期。\n[44.8s] The platform roadmap review lands in the second week of January.\n[52.3s] 好，感谢大家今年的努力，提前祝新年快乐。"
                )
            ]
        )
    ]

    // MARK: - Retrieval checks

    /// Literal keyword queries only. English, Mandarin, code-switched,
    /// recurring decisions, spoken corrections, title-only fallback, and
    /// deliberately absent facts. Expected winners are unique or rely on the
    /// deterministic newest-first ordering of the search results.
    static let checks: [Check] = [
        // English: unique keyword in a single transcript.
        Check(
            query: "microphone array",
            expectedMeetingTitle: "Kestrel kick-off and scope",
            expectedExcerpt: "Kestrel uses a 12 microphone array"
        ),
        // English: deadline correction with a digit-transposition distractor.
        Check(
            query: "December 18, not December 8",
            expectedMeetingTitle: "Kestrel schedule and deadline review",
            expectedExcerpt: "pilot units ship on December 18, not December 8"
        ),
        // English: recurring decision; the newest of two matching meetings wins.
        Check(
            query: "export button",
            expectedMeetingTitle: "Kestrel pilot readiness review",
            expectedExcerpt: "the export button stays out of the build"
        ),
        // Mandarin: quantity correction with a near-number distractor.
        Check(
            query: "先做五台，不是五十台",
            expectedMeetingTitle: "Kestrel pilot batch planning",
            expectedExcerpt: "第一批先做五台，不是五十台"
        ),
        // Mandarin supplier name shared by three meetings; newest wins and the
        // preview must come from the zh-CN pass of the two-pass risk review.
        Check(
            query: "恒宇",
            expectedMeetingTitle: "Kestrel risk review",
            expectedExcerpt: "恒宇加了镀金工序"
        ),
        // Code-switched: an English phrase embedded in a zh-CN pass.
        Check(
            query: "charging case的DFM",
            expectedMeetingTitle: "Kestrel charging case supplier call",
            expectedExcerpt: "把charging case的DFM报告加进tracker"
        ),
        // Mandarin: transfer cut-off correction.
        Check(
            query: "不是下午四点",
            expectedMeetingTitle: "Marlin transfer cut-off alignment",
            expectedExcerpt: "截单是下午三点，不是下午四点"
        ),
        // Code-switched: latency improvement with near-number distractors.
        Check(
            query: "从300ms降到了280ms",
            expectedMeetingTitle: "Aurora latency working session",
            expectedExcerpt: "Hana把首屏渲染从300ms降到了280ms"
        ),
        // English: pricing correction with transposed digits.
        Check(
            query: "49 dollars per seat, not 94",
            expectedMeetingTitle: "Aurora pricing alignment",
            expectedExcerpt: "The enterprise tier is 49 dollars per seat, not 94"
        ),
        // English: recurring policy; the retro re-affirmation outranks the original.
        Check(
            query: "48 hour refund window",
            expectedMeetingTitle: "Bramble pilot retro",
            expectedExcerpt: "The 48 hour refund window stays"
        ),
        // Mandarin: glossary freeze date correction.
        Check(
            query: "十一月二十号，不是十一月二号",
            expectedMeetingTitle: "Lantern术语表冻结评审",
            expectedExcerpt: "冻结日期是十一月二十号，不是十一月二号"
        ),
        // English: title-only fallback on a meeting with no transcript passes.
        Check(
            query: "postmortem",
            expectedMeetingTitle: "Aurora chart outage postmortem",
            expectedExcerpt: nil
        ),
        // Missing fact: a cloud migration was never discussed anywhere.
        Check(
            query: "Azure",
            expectedMeetingTitle: nil,
            expectedExcerpt: nil
        ),
        // Missing near-match name: Winnie exists throughout, Wendy never does.
        Check(
            query: "Wendy",
            expectedMeetingTitle: nil,
            expectedExcerpt: nil
        ),
        // Missing Mandarin fact: funding was never discussed in Mandarin.
        Check(
            query: "融资",
            expectedMeetingTitle: nil,
            expectedExcerpt: nil
        )
    ]
}
